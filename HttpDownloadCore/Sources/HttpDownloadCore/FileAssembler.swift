import Foundation

public struct AssemblyPart: Sendable, Equatable {
    public var url: URL
    public var expectedLength: Int64?
    public init(url: URL, expectedLength: Int64?) { self.url = url; self.expectedLength = expectedLength }
}

public enum AssemblyError: Error, Equatable {
    case partMissing(index: Int)
    case partSizeMismatch(index: Int, expected: Int64, actual: Int64)
    case totalMismatch(expected: Int64, actual: Int64)
    case io(String)
    /// Part files were already deleted when the failure happened: the download must restart.
    case failedAfterConsuming(String)
}

public enum PartPolicy: Sendable {
    /// Needs room for parts + final file, but a failure leaves the parts intact.
    case keepUntilFinished
    /// Deletes each part once copied, so peak usage is about one file; a failure forces a restart.
    case consumeAsWritten
}

/// Joins downloaded chunks into the final file safely:
/// 1. every part is checked first (nothing is written if any part is missing or the wrong size),
/// 2. several parts are copied into a temporary file on the same volume (a single part is used as it is),
/// 3. the finished file is moved into place atomically under a unique name.
/// A partial file therefore never appears in the downloads folder.
public struct FileAssembler {
    /// Extension of the half-written file in the work directory. The manager deletes leftovers of this kind when it starts.
    static let temporaryExtension = "assembling"

    private let fileManager: FileManager
    private let bufferSize: Int

    public init(fileManager: FileManager = .default, bufferSize: Int = 1 << 20) {
        self.fileManager = fileManager
        self.bufferSize = max(4096, bufferSize)
    }

    @discardableResult
    public func assemble(parts: [AssemblyPart], expectedTotal: Int64?, finalDirectory: URL, desiredFilename: String,
                         workDirectory: URL, policy: PartPolicy = .keepUntilFinished,
                         progress: ((Int64) -> Void)? = nil) throws -> URL {
        // 1. verify before touching anything
        var actualTotal: Int64 = 0
        for (i, part) in parts.enumerated() {
            guard let attrs = try? fileManager.attributesOfItem(atPath: part.url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else { throw AssemblyError.partMissing(index: i) }
            if let expected = part.expectedLength, expected != size {
                throw AssemblyError.partSizeMismatch(index: i, expected: expected, actual: size)
            }
            actualTotal += size
        }
        if let expected = expectedTotal, expected != actualTotal {
            throw AssemblyError.totalMismatch(expected: expected, actual: actualTotal)
        }

        // A single part already is the whole file: move it. Copying it takes time and, for a while, twice its size in free space.
        if parts.count == 1 {
            do {
                let destination = try moveIntoPlace(parts[0].url, finalDirectory: finalDirectory, desiredFilename: desiredFilename)
                progress?(actualTotal)
                return destination
            } catch {
                throw AssemblyError.io("cannot move the finished file into place: \(error.localizedDescription)")
            }
        }

        // 2. stream into a temporary file
        do { try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true) }
        catch { throw AssemblyError.io("cannot create work directory: \(error.localizedDescription)") }
        let temp = workDirectory.appendingPathComponent("\(UUID().uuidString).\(Self.temporaryExtension)")
        guard fileManager.createFile(atPath: temp.path, contents: nil) else { throw AssemblyError.io("cannot create temporary file") }

        var consumedAny = false
        func fail(_ message: String) -> AssemblyError {
            try? fileManager.removeItem(at: temp)
            return consumedAny ? .failedAfterConsuming(message) : .io(message)
        }

        do {
            let out = try FileHandle(forWritingTo: temp)
            defer { try? out.close() }
            var written: Int64 = 0
            for part in parts {
                let input = try FileHandle(forReadingFrom: part.url)
                defer { try? input.close() }
                // Each read returns an autoreleased buffer on Apple systems. Without a pool per round they all stay in memory
                // until the whole file is joined, so memory use grows with the file size.
                while try drained({ () throws -> Bool in
                    guard let data = try input.read(upToCount: bufferSize), !data.isEmpty else { return false }
                    try out.write(contentsOf: data)
                    written += Int64(data.count)
                    progress?(written)
                    return true
                }) {}
                if policy == .consumeAsWritten {
                    try fileManager.removeItem(at: part.url)
                    consumedAny = true
                }
            }
            try out.synchronize()
            let size = (try fileManager.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)?.int64Value ?? -1
            if size != actualTotal { throw AssemblyError.totalMismatch(expected: actualTotal, actual: size) }
        } catch let e as AssemblyError {
            throw (consumedAny ? AssemblyError.failedAfterConsuming(String(describing: e)) : e).cleaning(temp, fileManager)
        } catch {
            throw fail(error.localizedDescription)
        }

        // 3. move into place atomically under a unique name
        do {
            let destination = try moveIntoPlace(temp, finalDirectory: finalDirectory, desiredFilename: desiredFilename)
            if policy == .keepUntilFinished { for p in parts { try? fileManager.removeItem(at: p.url) } }
            return destination
        } catch {
            throw fail("cannot move the finished file into place: \(error.localizedDescription)")
        }
    }

    /// Moves `source` into `finalDirectory` under a free version of the wanted name; an existing file is never replaced.
    private func moveIntoPlace(_ source: URL, finalDirectory: URL, desiredFilename: String) throws -> URL {
        let name = FilenameSanitizer.sanitize(desiredFilename)
        try fileManager.createDirectory(at: finalDirectory, withIntermediateDirectories: true)
        var lastError: Error?
        for _ in 0..<5 {
            let unique = UniqueFilename.resolve(name) { fileManager.fileExists(atPath: finalDirectory.appendingPathComponent($0).path) }
            let destination = finalDirectory.appendingPathComponent(unique)
            do {
                try fileManager.moveItem(at: source, to: destination)
                return destination
            } catch { lastError = error }
        }
        throw lastError ?? CocoaError(.fileWriteUnknown)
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

private extension AssemblyError {
    func cleaning(_ temp: URL, _ fm: FileManager) -> AssemblyError {
        try? fm.removeItem(at: temp)
        return self
    }
}
