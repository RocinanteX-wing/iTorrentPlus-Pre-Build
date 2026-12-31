import Foundation
import DownloadSupport

/// Queue, scheduling, retries, pause/resume and recovery for HTTP downloads. Each download is written into its file in
/// the downloads folder while it arrives.
/// All state lives inside this actor; the network is reached only through `HttpTransport`.
public actor HttpDownloadManager {
    // MARK: dependencies
    private let persistence: DownloadPersistenceManager
    private let transport: HttpTransport
    private let downloadsDirectory: URL
    private var settings: HttpDownloadSettings
    private let statistics: DownloadStatisticsManager
    private let spaceGuard: DiskSpaceGuard
    private let clock: ManagerClock
    private let sleeper: @Sendable (TimeInterval) async -> Void
    private let persistInterval: TimeInterval

    // MARK: state
    private var records: [UUID: HttpDownloadRecord] = [:]
    private var order: [UUID] = []
    private var inFlight: [UUID: Set<Int>] = [:]
    private var tokens: [LiveChunkKey: UUID] = [:]
    private var retryWait: [LiveChunkKey: Task<Void, Never>] = [:]
    private var probeToken: [UUID: Int] = [:]
    private var probeAttempts: [UUID: Int] = [:]
    private var restartIfChanged: Set<UUID> = []
    private var finishRestarts: [UUID: Int] = [:]
    /// A download whose server asked for fewer requests. Not kept across restarts.
    private struct Throttle {
        var limit: Int                          // connections used for now
        var wait: Task<Void, Never>?            // nothing new is asked for until this ends
        var refusals = 0                        // waits in a row without a single piece arriving
        var arrived = 0                         // pieces since the limit last changed
    }
    private var throttles: [UUID: Throttle] = [:]
    /// Waits in a row after which a download gives up (about six minutes with the default waits).
    static let maxRefusals = 10
    /// How a part left by an earlier version gets into the file (replaced by tests).
    private var partCopier: @Sendable (URL, URL, Int64) throws -> Void = { try HttpDownloadManager.copy($0, into: $1, at: $2) }
    func setPartCopier(_ copier: @escaping @Sendable (URL, URL, Int64) throws -> Void) { partCopier = copier }
    private var eventTask: Task<Void, Never>?
    private var persistTask: Task<Void, Never>?
    private var lastPublish: TimeInterval = -100
    private let continuation: AsyncStream<[HttpDownloadRecord]>.Continuation
    public nonisolated let updates: AsyncStream<[HttpDownloadRecord]>

    public init(persistence: DownloadPersistenceManager, transport: HttpTransport, downloadsDirectory: URL,
                settings: HttpDownloadSettings = .default, statistics: DownloadStatisticsManager = DownloadStatisticsManager(),
                spaceGuard: DiskSpaceGuard = DiskSpaceGuard(), clock: ManagerClock = SystemManagerClock(),
                persistInterval: TimeInterval = 1.0,
                sleeper: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }) {
        self.persistence = persistence; self.transport = transport; self.downloadsDirectory = downloadsDirectory
        self.settings = settings; self.statistics = statistics; self.spaceGuard = spaceGuard
        self.clock = clock; self.sleeper = sleeper; self.persistInterval = persistInterval
        var cont: AsyncStream<[HttpDownloadRecord]>.Continuation!
        self.updates = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    // MARK: lifecycle

    /// Loads the queue, reconciles it with what the OS and the disk still have, and starts processing.
    public func start() async {
        guard eventTask == nil else { return }
        let events = transport.events
        eventTask = Task { [weak self] in
            for await event in events { await self?.handle(event) }
        }
        let loaded = (try? persistence.load()) ?? []
        let persistence = self.persistence
        let folder = downloadsDirectory
        let report = RecoveryPlanner.reconcile(records: loaded, partLength: { persistence.partLength(for: $0, chunk: $1) },
                                               hasFile: { record in
            record.targetFilename.map { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) } ?? false
        }, autoResume: true)
        for r in report.records {
            records[r.id] = r; order.append(r.id)
            if let seconds = r.activeSeconds { statistics.restore(id: r.id, activeSeconds: seconds) }
        }
        for id in order { adoptLegacyParts(id) }
        persistence.removeOrphanedParts(keeping: Set(order))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(".incoming"))   // where earlier versions joined parts
        for (id, action) in report.actions where action == .assemble { finishDownload(id) }
        persistNow(); publish(force: true); schedule()
    }

    public func updateSettings(_ new: HttpDownloadSettings) { settings = new; schedule() }

    // MARK: public API

    @discardableResult
    public func add(url: URL, filename: String? = nil, connections: Int? = nil, headers: [String: String] = [:]) throws -> UUID {
        guard let key = URLKey.key(for: url) else { throw HttpDownloadError.unsupportedURL }
        if url.scheme?.lowercased() == "http" && !settings.allowInsecureHTTP { throw HttpDownloadError.insecureNotAllowed }
        if let existing = records.values.first(where: { $0.urlKey == key }) { throw HttpDownloadError.duplicate(existing: existing.id) }
        let custom = filename.map { FilenameSanitizer.sanitize($0, fallback: "") }.flatMap { $0.isEmpty ? nil : $0 }
        let guessed = FilenameResolver.resolve(contentDisposition: nil, url: url)
        var r = HttpDownloadRecord(originalURL: url, filename: custom ?? guessed,
                                   connectionCount: connections ?? settings.defaultConnections, requestHeaders: headers,
                                   createdAt: clock.date())
        r.hasCustomFilename = custom != nil
        records[r.id] = r; order.append(r.id)
        persistNow(); publish(force: true); schedule()
        return r.id
    }

    public func pause(_ id: UUID) throws {
        var r = try require(id)
        guard r.status == .queued || r.status == .probing || r.status == .downloading || r.status == .retrying else {
            throw HttpDownloadError.invalidState("cannot pause a download that is \(r.status.rawValue)")
        }
        stopWork(id)
        discardInFlightProgress(&r)
        r.status = .paused
        statistics.pause(id: id)
        records[id] = r
        persistNow(); publish(force: true); schedule()
    }

    public func resume(_ id: UUID) throws {
        var r = try require(id)
        guard r.status == .paused else { throw HttpDownloadError.invalidState("only paused downloads can be resumed") }
        r.status = .queued
        records[id] = r
        persistNow(); publish(force: true); schedule()
    }

    /// For failed / needs-attention downloads: probes again. If the file changed on the server since the
    /// download started, the partial data is discarded and the download starts over.
    public func retry(_ id: UUID) throws {
        var r = try require(id)
        guard r.status == .failed || r.status == .needsAttention else {
            throw HttpDownloadError.invalidState("only failed or attention-needed downloads can be retried")
        }
        r.status = .queued; r.attention = nil; r.lastError = nil
        for i in r.chunks.indices { r.chunks[i].attempts = 0 }            // a manual retry gets a fresh budget
        r.acceptsRanges = r.chunks.isEmpty ? nil : r.acceptsRanges
        records[id] = r
        probeAttempts[id] = 0
        restartIfChanged.insert(id)
        forceReprobe.insert(id)
        persistNow(); publish(force: true); schedule()
    }
    private var forceReprobe: Set<UUID> = []

    public func setConnections(_ id: UUID, to count: Int) throws {
        var r = try require(id)
        r.connectionCount = ConnectionLimits.clamp(count)
        records[id] = r
        persistNow(); publish(force: true); schedule()
    }

    /// Takes effect with the next request; what is already being received is not interrupted.
    public func setPriorities(_ id: UUID, _ priorities: DownloadPriorities) throws {
        var r = try require(id)
        r.priorities = priorities
        records[id] = r
        persistNow(); publish(force: true); schedule()
    }

    public func remove(_ id: UUID, deleteFiles: Bool) throws {
        let r = try require(id)
        stopWork(id)                        // after this nothing writes into the file any more
        persistence.removeParts(for: id)
        // A file that is not complete is of no use to anyone; a finished one only goes when asked.
        if r.status != .completed { deleteFile(named: r.targetFilename) }
        else if deleteFiles { deleteFile(named: r.finalFilename) }
        records[id] = nil; order.removeAll { $0 == id }
        inFlight[id] = nil; probeAttempts[id] = nil; finishRestarts[id] = nil
        statistics.remove(id: id)
        persistNow(); publish(force: true); schedule()
    }

    public func snapshot() -> [HttpDownloadRecord] { order.compactMap { records[$0] } }
    public func record(_ id: UUID) -> HttpDownloadRecord? { records[id] }
    public func statistics(for id: UUID) -> DownloadStatistics? {
        records[id].map { statistics.snapshot(for: $0, activeConnections: inFlight[id]?.count ?? 0, now: clock.now()) }
    }

    /// Writes the queue to disk now (also used by tests and when the app is about to be suspended).
    public func flush() { persistNow() }

    // MARK: scheduling

    private func schedule() {
        var active = order.filter { id in records[id].map { [.probing, .downloading, .retrying].contains($0.status) } ?? false }.count
        for id in order where records[id]?.status == .queued && active < settings.maxSimultaneousDownloads {
            begin(id); active += 1
        }
        for id in order { fillChunks(id) }
    }

    private func begin(_ id: UUID) {
        guard var r = records[id] else { return }
        if r.startedAt == nil { r.startedAt = clock.date() }
        let canSkipProbe = r.acceptsRanges != nil && !r.chunks.isEmpty && !forceReprobe.contains(id)
        if canSkipProbe {
            r.status = .downloading
            records[id] = r
            statistics.resume(id: id, at: clock.now(), downloadedBytes: r.downloadedBytes)
        } else {
            r.status = .probing
            records[id] = r
            startProbe(id)
        }
        persistNow(); publish(force: true)
    }

    private func fillChunks(_ id: UUID) {
        guard let waiting = records[id], waiting.status == .downloading || waiting.status == .retrying else { return }
        if throttles[id]?.wait != nil { refreshStatus(id); return }
        let allowed = min(waiting.connectionCount, throttles[id]?.limit ?? waiting.connectionCount)
        let free = allowed - (inFlight[id]?.count ?? 0)
        guard free > 0, waiting.chunks.contains(where: { $0.phase == .pending && retryWait[LiveChunkKey(id: id, index: $0.index)] == nil })
        else { refreshStatus(id); return }
        guard ensureTarget(id), var r = records[id], let name = r.targetFilename else { return }

        var running = inFlight[id] ?? []
        var changed = false
        for i in ChunkOrder.pending(r.chunks, priorities: r.priorities ?? .init(), connections: r.connectionCount)
        where running.count < allowed {
            let key = LiveChunkKey(id: id, index: r.chunks[i].index)
            if retryWait[key] != nil { continue }
            let spec = makeSpec(r, chunk: r.chunks[i], file: downloadsDirectory.appendingPathComponent(name))
            r.chunks[i].phase = .inFlight; r.chunks[i].bytesReceived = 0
            running.insert(r.chunks[i].index)
            tokens[key] = spec.token
            transport.start(spec)
            changed = true
        }
        inFlight[id] = running
        if changed { records[id] = r }
        refreshStatus(id)
    }

    private func makeSpec(_ r: HttpDownloadRecord, chunk: ChunkState, file: URL) -> ChunkRequestSpec {
        var range: ClosedRange<Int64>?
        var ifRange: String?
        if r.acceptsRanges == true, let cr = chunk.range {
            let wholeFile = r.chunks.count == 1 && cr.lowerBound == 0 && r.totalBytes == cr.upperBound + 1
            if !wholeFile { range = cr; ifRange = r.validators.ifRangeValue }
        }
        return ChunkRequestSpec(downloadID: r.id, chunkIndex: chunk.index, url: r.currentURL, range: range, ifRange: ifRange,
                                headers: r.requestHeaders, allowsCellular: settings.allowsCellular,
                                destination: file, offset: range?.lowerBound ?? 0)
    }

    // MARK: the download's file

    /// Makes sure the file the chunks write into exists. A new one gets a free name and, when the size is known, its full
    /// length (without occupying the space yet). If an earlier file is gone (moved or deleted in Files), what had been
    /// written went with it, so those chunks are asked for again. False: the download has been failed.
    private func ensureTarget(_ id: UUID) -> Bool {
        guard var r = records[id] else { return false }
        let files = FileManager.default
        if let name = r.targetFilename {
            if files.fileExists(atPath: downloadsDirectory.appendingPathComponent(name).path) { return true }
            transport.cancel(downloadID: id, chunk: nil)
            for key in tokens.keys where key.id == id { tokens[key] = nil }
            inFlight[id] = []
            for i in r.chunks.indices { r.chunks[i].phase = .pending; r.chunks[i].bytesReceived = 0 }
            r.targetFilename = nil
            r.lastError = "The file was moved or deleted; downloading it again."
        }
        do {
            try files.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
            let name = UniqueFilename.resolve(FilenameSanitizer.sanitize(r.filename)) {
                files.fileExists(atPath: downloadsDirectory.appendingPathComponent($0).path)
            }
            let url = downloadsDirectory.appendingPathComponent(name)
            guard files.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            if let total = r.totalBytes, total > 0 {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(total))
            }
            r.targetFilename = name
        } catch {
            records[id] = r
            failTerminal(id, "The file could not be created: \(URLRedaction.redactingURLs(in: error.localizedDescription))")
            return false
        }
        records[id] = r
        persistNow()            // the file is on disk: remember which one it is before writing into it
        return true
    }

    private func deleteFile(named name: String?) {
        guard let name else { return }
        try? FileManager.default.removeItem(at: downloadsDirectory.appendingPathComponent(name))
    }

    /// Earlier versions stored each finished chunk in a part file and joined them at the end. Move what is there into the
    /// download's own file, one part at a time, so that no progress is lost and little extra space is needed.
    private func adoptLegacyParts(_ id: UUID) {
        guard let r = records[id], r.status != .completed else { return }
        let parts = r.chunks.filter { $0.phase == .done && persistence.partLength(for: id, chunk: $0.index) != nil }
        guard !parts.isEmpty, ensureTarget(id), let name = records[id]?.targetFilename else { return }
        let file = downloadsDirectory.appendingPathComponent(name)
        for chunk in parts {
            let part = persistence.partURL(for: id, chunk: chunk.index)
            do {
                if r.chunks.count == 1 {                // the part is the whole file: moving needs no extra space
                    try FileManager.default.removeItem(at: file)
                    try FileManager.default.moveItem(at: part, to: file)
                } else {
                    try partCopier(part, file, chunk.start)
                    try FileManager.default.removeItem(at: part)
                }
            } catch {
                guard var changed = records[id], let i = changed.chunks.firstIndex(where: { $0.index == chunk.index }) else { continue }
                changed.chunks[i].phase = .pending; changed.chunks[i].bytesReceived = 0
                records[id] = changed                   // fetch this one again
            }
        }
    }

    private static func copy(_ source: URL, into file: URL, at offset: Int64) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        try output.seek(toOffset: UInt64(offset))
        while try drained({ () throws -> Bool in
            guard let data = try input.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            try output.write(contentsOf: data)
            return true
        }) {}
    }

    private func refreshStatus(_ id: UUID) {
        guard var r = records[id], r.status == .downloading || r.status == .retrying else { return }
        let waiting = retryWait.keys.contains { $0.id == id } || throttles[id]?.wait != nil
        let desired: UnifiedStatus = ((inFlight[id]?.isEmpty ?? true) && waiting) ? .retrying : .downloading
        if desired != r.status { r.status = desired; records[id] = r; publish(force: true) }
    }

    // MARK: probing

    private func startProbe(_ id: UUID) {
        guard let r = records[id] else { return }
        let token = (probeToken[id] ?? 0) + 1
        probeToken[id] = token
        let url = r.currentURL, headers = r.requestHeaders, cellular = settings.allowsCellular
        let transport = self.transport
        Task { [weak self] in
            let answers = await transport.probe(url: url, headers: headers, allowsCellular: cellular)
            await self?.probeFinished(id, token: token, answers: answers)
        }
    }

    private func probeFinished(_ id: UUID, token: Int, answers: ProbeResponses) async {
        guard probeToken[id] == token, var r = records[id], r.status == .probing else { return }   // paused / removed meanwhile
        let result: ProbeResult
        do {
            result = try ProbeInterpreter.interpret(head: answers.head, rangeProbe: answers.rangeProbe, requestedURL: r.currentURL)
        } catch let failure as ProbeFailure {
            switch failure {
            case .accessDenied(let code):
                fail(id, attention: code == 401 ? .authenticationRequired : .accessDenied, "The server refused access (\(code)).")
            case .notFound(let code):
                fail(id, attention: .accessDenied, "The link is no longer available (\(code)).")
            case .serverError, .noResponse:
                let n = (probeAttempts[id] ?? 0) + 1
                probeAttempts[id] = n
                if settings.retry.shouldRetry(afterFailures: n) {
                    r.retryCount += 1; records[id] = r
                    let delay = settings.retry.delay(afterFailures: n)
                    publish(force: true)
                    Task { [weak self] in
                        await self?.sleeper(delay)
                        await self?.restartProbe(id, token: token)
                    }
                } else {
                    failTerminal(id, "The server could not be reached.")
                }
            case .unexpectedStatus(let code):
                failTerminal(id, "Unexpected server answer (\(code)).")
            }
            return
        } catch { failTerminal(id, "Probe failed."); return }
        applyProbe(id, result)
    }

    private func restartProbe(_ id: UUID, token: Int) {
        guard probeToken[id] == token, records[id]?.status == .probing else { return }
        startProbe(id)
    }

    private func applyProbe(_ id: UUID, _ result: ProbeResult) {
        guard var r = records[id] else { return }
        r.currentURL = result.finalURL
        r.isInsecure = r.originalURL.scheme?.lowercased() == "http" || result.finalURL.scheme?.lowercased() == "http"
        if r.isInsecure && !settings.allowInsecureHTTP { failTerminal(id, "Connections that are not encrypted are disabled."); return }

        let hadData = r.chunks.contains { $0.phase != .pending }
        let changed = hadData && (
            (r.totalBytes != nil && result.totalBytes != r.totalBytes) ||
            r.validators.compare(to: result.validators) == .different ||
            (r.acceptsRanges == true && !result.acceptsRanges))
        var keepChunks = !r.chunks.isEmpty
        if changed {
            if restartIfChanged.contains(id) { persistence.removeParts(for: id); keepChunks = false }
            else { fail(id, attention: .fileChanged, "The file changed on the server."); return }
        }
        restartIfChanged.remove(id); forceReprobe.remove(id); probeAttempts[id] = 0

        r.totalBytes = result.totalBytes
        r.acceptsRanges = result.acceptsRanges
        r.validators = result.validators
        if !r.hasCustomFilename { r.filename = result.suggestedFilename }
        if !keepChunks || r.chunks.isEmpty {
            r.chunks = ChunkPlanner.plan(totalBytes: r.totalBytes, acceptsRanges: result.acceptsRanges,
                                         connections: r.connectionCount, config: settings.chunking)
        }
        if !keepChunks { deleteFile(named: r.targetFilename); r.targetFilename = nil }
        if let total = r.totalBytes {
            // What is already written occupies its space.
            let written = r.chunks.reduce(into: Int64(0)) { if $1.phase == .done { $0 += $1.length ?? 0 } }
            let needed = max(0, total - written) + settings.chunking.maxChunkSize
            if (try? spaceGuard.ensure(requiredBytes: needed, at: downloadsDirectory)) == nil {
                records[id] = r
                fail(id, attention: .insufficientSpace, "Not enough free space for this download.")
                return
            }
        }
        r.status = .downloading
        records[id] = r
        statistics.resume(id: id, at: clock.now(), downloadedBytes: r.downloadedBytes)
        persistNow(); publish(force: true)
        if r.chunks.isEmpty { finishDownload(id) } else { schedule() }
    }

    // MARK: transport events

    private func handle(_ event: TransportEvent) {
        switch event {
        case .progress(let id, let chunk, let token, let bytes):
            if tokens[LiveChunkKey(id: id, index: chunk)] == token { chunkProgress(id, chunk, bytes) }
        case .finished(let id, let chunk, let token, let response, let size):
            let key = LiveChunkKey(id: id, index: chunk)
            guard tokens[key] == token else { return }                 // late event of a cancelled request
            tokens[key] = nil
            chunkFinished(id, chunk, response, size)
        case .failed(let id, let chunk, let token, let failure):
            let key = LiveChunkKey(id: id, index: chunk)
            guard tokens[key] == token else { return }
            tokens[key] = nil
            chunkFailed(id, chunk, failure)
        }
    }

    private func chunkProgress(_ id: UUID, _ index: Int, _ bytes: Int64) {
        guard var r = records[id], let i = r.chunks.firstIndex(where: { $0.index == index }), r.chunks[i].phase == .inFlight else { return }
        r.chunks[i].bytesReceived = max(r.chunks[i].bytesReceived, bytes)
        records[id] = r
        statistics.update(id: id, downloadedBytes: r.downloadedBytes, at: clock.now())
        publish(force: false)
    }

    private func chunkFinished(_ id: UUID, _ index: Int, _ response: HTTPResponseInfo, _ size: Int64) {
        guard var r = records[id], let i = r.chunks.firstIndex(where: { $0.index == index }), r.chunks[i].phase == .inFlight else { return }
        inFlight[id]?.remove(index)
        let chunk = r.chunks[i]
        var verdict: RangeVerdict
        if r.acceptsRanges == true, let range = chunk.range, !(r.chunks.count == 1 && r.totalBytes == range.upperBound + 1 && range.lowerBound == 0) {
            verdict = RangeResponseValidator.verdict(for: response, expecting:
                RangeExpectation(range: range, knownTotal: r.totalBytes, validators: r.validators))
        } else {
            verdict = RangeResponseValidator.verdictForFullResponse(response, expectedTotal: r.totalBytes, validators: r.validators)
        }
        if verdict == .accepted, let expected = chunk.length, expected != size {
            verdict = .rangeMismatch("received \(size) bytes, expected \(expected)")
        }
        if verdict == .accepted, chunk.isOpenEnded, size == 0 { verdict = .rangeMismatch("empty body") }

        switch verdict {
        case .accepted:
            pieceArrived(id, connections: r.connectionCount)
            r.chunks[i].phase = .done; r.chunks[i].bytesReceived = size
            if chunk.isOpenEnded { r.chunks[i].end = size - 1; r.totalBytes = size }
            records[id] = r
            statistics.update(id: id, downloadedBytes: r.downloadedBytes, at: clock.now())
            if r.allChunksDone { persistNow(); publish(force: true); finishDownload(id) }
            else { schedulePersist(); publish(force: false); schedule() }
        case .rangeIgnored:
            fallBackToSingleStream(id)
        case .fileChanged, .unsatisfiable:
            fail(id, attention: .fileChanged, "The file changed on the server.")
        case .accessDenied(let code):
            fail(id, attention: code == 401 ? .authenticationRequired : .accessDenied, "The server refused access (\(code)).")
        case .rangeMismatch(let why):
            retryChunk(id, index, reason: why, exhausted: .rangeUnreliable)
        case .retryable(let code):
            let asked = response.header("Retry-After")
            if code == 429 || (code == 503 && asked != nil) {
                serverBusy(id, index, code: code, retryAfter: asked.flatMap { RetryAfter.seconds(from: $0, now: clock.date()) })
            } else {
                retryChunk(id, index, reason: "server answered \(code)", exhausted: nil)
            }
        case .failed(let code):
            failTerminal(id, "Unexpected server answer (\(code)).")
        }
    }

    private func chunkFailed(_ id: UUID, _ index: Int, _ failure: TransportFailure) {
        guard let r = records[id], let i = r.chunks.firstIndex(where: { $0.index == index }), r.chunks[i].phase == .inFlight else { return }
        inFlight[id]?.remove(index)
        switch failure.kind {
        case .cancelled:
            var r2 = r; r2.chunks[i].phase = .pending; r2.chunks[i].bytesReceived = 0; records[id] = r2
        case .insecureRedirect:
            failTerminal(id, "Redirect to an unencrypted address was blocked.")
        case .outOfSpace:
            fail(id, attention: .insufficientSpace, "Not enough free space to save the file.")
        case .connectivity, .fileUnavailable, .other:
            // A missing file is noticed when the next request is prepared (`ensureTarget`).
            retryChunk(id, index, reason: URLRedaction.redactingURLs(in: failure.message), exhausted: nil)
        }
    }

    /// Back off, then try the chunk again; when the budget is spent the item stops (needs attention or failed).
    private func retryChunk(_ id: UUID, _ index: Int, reason: String, exhausted: AttentionReason?) {
        guard var r = records[id], let i = r.chunks.firstIndex(where: { $0.index == index }) else { return }
        r.chunks[i].attempts += 1
        r.chunks[i].phase = .pending; r.chunks[i].bytesReceived = 0
        let attempts = r.chunks[i].attempts
        guard settings.retry.shouldRetry(afterFailures: attempts) else {
            records[id] = r
            if let reason = exhausted { fail(id, attention: reason, "Giving up after \(attempts) attempts: \(reason)") }
            else { failTerminal(id, "Giving up after \(attempts) attempts: \(URLRedaction.redactingURLs(in: reason))") }
            return
        }
        r.retryCount += 1
        r.lastError = URLRedaction.redactingURLs(in: reason)
        records[id] = r
        let key = LiveChunkKey(id: id, index: index)
        let delay = settings.retry.delay(afterFailures: attempts)
        retryWait[key]?.cancel()
        retryWait[key] = Task { [weak self] in
            await self?.sleeper(delay)
            if Task.isCancelled { return }
            await self?.retryDelayElapsed(key)
        }
        refreshStatus(id); persistNow(); publish(force: true)
    }

    // MARK: a busy server

    /// "Too many requests" is not a failure of the piece: it does not count against its attempts. Wait as long as the
    /// server says (or longer each time when it does not), then go on with half the connections.
    private func serverBusy(_ id: UUID, _ index: Int, code: Int, retryAfter: TimeInterval?) {
        guard var r = records[id], let i = r.chunks.firstIndex(where: { $0.index == index }) else { return }
        r.chunks[i].phase = .pending; r.chunks[i].bytesReceived = 0
        records[id] = r
        var throttle = throttles[id] ?? Throttle(limit: r.connectionCount)
        // The requests that were already on their way are refused too; one wait covers them all.
        guard throttle.wait == nil else { refreshStatus(id); return }

        throttle.refusals += 1
        guard throttle.refusals <= Self.maxRefusals else {
            failTerminal(id, "The server keeps answering \(code) (too many requests). Try again later.")
            return
        }
        throttle.limit = max(1, min(throttle.limit, r.connectionCount) / 2)
        throttle.arrived = 0
        let delay = min(max(retryAfter ?? min(60, pow(2, Double(throttle.refusals))), 1), 600)
        throttle.wait = Task { [weak self] in
            await self?.sleeper(delay)
            if Task.isCancelled { return }
            await self?.busyWaitElapsed(id)
        }
        throttles[id] = throttle
        r.retryCount += 1
        r.lastError = "Server is busy (\(code)): waiting \(Int(delay)) s, then \(throttle.limit) connection(s)"
        records[id] = r
        refreshStatus(id); persistNow(); publish(force: true)
    }

    private func busyWaitElapsed(_ id: UUID) {
        throttles[id]?.wait = nil
        schedule()
    }

    /// Pieces are arriving again: after every four, use one more connection, up to the chosen number.
    private func pieceArrived(_ id: UUID, connections: Int) {
        guard var throttle = throttles[id] else { return }
        throttle.refusals = 0
        throttle.arrived += 1
        if throttle.arrived >= 4 { throttle.limit += 1; throttle.arrived = 0 }
        throttles[id] = throttle.limit >= connections && throttle.wait == nil ? nil : throttle
    }

    private func retryDelayElapsed(_ key: LiveChunkKey) {
        retryWait[key] = nil
        schedule()
    }

    /// The server turned out to ignore `Range`: restart this download as one plain request.
    private func fallBackToSingleStream(_ id: UUID) {
        guard var r = records[id] else { return }
        stopWork(id)
        persistence.removeParts(for: id)
        r.acceptsRanges = false
        r.chunks = ChunkPlanner.plan(totalBytes: r.totalBytes, acceptsRanges: false, connections: 1, config: settings.chunking)
        r.retryCount += 1
        r.lastError = "Server ignores range requests; continuing with a single connection."
        r.status = .downloading
        records[id] = r
        inFlight[id] = []
        persistNow(); publish(force: true); schedule()
    }

    // MARK: finishing

    /// Every chunk has been written into the file.
    private func finishDownload(_ id: UUID) {
        if records[id]?.chunks.isEmpty == true, !ensureTarget(id) { return }        // an empty file has no chunk to create it
        guard var r = records[id] else { return }
        // The file has its full size from the start, so only the chunks can say whether everything is in it.
        guard r.chunks.isEmpty || r.allChunksDone else {
            r.status = .queued; records[id] = r
            schedule()
            return
        }
        let url = r.targetFilename.map { downloadsDirectory.appendingPathComponent($0) }
        guard let url, var size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size].flatMap({ ($0 as? NSNumber)?.int64Value })
        else { restartFromZero(id, "The file was moved or deleted; downloading it again."); return }
        if let total = r.totalBytes, size > total, let handle = try? FileHandle(forWritingTo: url) {
            // Left over from an earlier, longer attempt of unknown length.
            if (try? handle.truncate(atOffset: UInt64(total))) != nil { size = total }
            try? handle.close()
        }
        if let total = r.totalBytes, size != total { restartFromZero(id, "The file has the wrong size; downloading it again."); return }
        r.status = .completed; r.finalFilename = r.targetFilename; r.completedAt = clock.date()
        r.lastError = nil; r.attention = nil
        if let t = r.totalBytes { for i in r.chunks.indices { r.chunks[i].bytesReceived = r.chunks[i].length ?? t } }
        records[id] = r
        persistence.removeParts(for: id)
        statistics.pause(id: id)
        persistNow(); publish(force: true); schedule()
    }

    private func restartFromZero(_ id: UUID, _ reason: String) {
        finishRestarts[id, default: 0] += 1
        guard finishRestarts[id] == 1 else { failTerminal(id, "The file could not be saved."); return }
        stopWork(id)
        guard var r = records[id] else { return }
        deleteFile(named: r.targetFilename); r.targetFilename = nil
        for i in r.chunks.indices { r.chunks[i].phase = .pending; r.chunks[i].bytesReceived = 0 }
        r.status = .downloading; r.lastError = reason
        records[id] = r
        persistNow(); publish(force: true); schedule()
    }

    // MARK: helpers

    private func require(_ id: UUID) throws -> HttpDownloadRecord {
        guard let r = records[id] else { throw HttpDownloadError.unknownDownload(id) }
        return r
    }

    /// Cancels every transport request and retry timer of a download.
    private func stopWork(_ id: UUID) {
        transport.cancel(downloadID: id, chunk: nil)
        for key in retryWait.keys where key.id == id { retryWait[key]?.cancel(); retryWait[key] = nil }
        throttles[id]?.wait?.cancel(); throttles[id] = nil
        inFlight[id] = []
        for key in tokens.keys where key.id == id { tokens[key] = nil }
        probeToken[id] = (probeToken[id] ?? 0) + 1
    }

    private func discardInFlightProgress(_ r: inout HttpDownloadRecord) {
        for i in r.chunks.indices where r.chunks[i].phase == .inFlight {
            r.chunks[i].phase = .pending; r.chunks[i].bytesReceived = 0     // the bytes are overwritten on the next attempt
        }
    }

    private func fail(_ id: UUID, attention: AttentionReason, _ message: String) {
        guard var r = records[id] else { return }
        stopWork(id)
        discardInFlightProgress(&r)
        r.status = .needsAttention; r.attention = attention; r.lastError = message
        records[id] = r
        statistics.pause(id: id)
        persistNow(); publish(force: true); schedule()
    }

    private func failTerminal(_ id: UUID, _ message: String) {
        guard var r = records[id] else { return }
        stopWork(id)
        discardInFlightProgress(&r)
        r.status = .failed; r.attention = nil; r.lastError = message
        records[id] = r
        statistics.pause(id: id)
        persistNow(); publish(force: true); schedule()
    }

    private func persistNow() {
        persistTask?.cancel(); persistTask = nil
        for id in order { if let seconds = statistics.activeTime(id: id) { records[id]?.activeSeconds = seconds } }
        try? persistence.save(order.compactMap { records[$0] })
    }

    private func schedulePersist() {
        guard persistTask == nil else { return }
        let interval = persistInterval
        persistTask = Task { [weak self] in
            await self?.sleeper(interval)
            if Task.isCancelled { return }
            await self?.persistTaskFired()
        }
    }
    private func persistTaskFired() { persistTask = nil; persistNow() }

    private func publish(force: Bool) {
        let t = clock.now()
        if !force && t - lastPublish < 0.25 { return }
        lastPublish = t
        continuation.yield(order.compactMap { records[$0] })
    }
}

/// Runs `body` in its own autorelease pool where there is one (Apple systems), so its temporary objects are freed at once.
private func drained<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}
