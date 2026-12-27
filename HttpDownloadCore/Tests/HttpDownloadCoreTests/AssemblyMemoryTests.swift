// Apple platforms only: the autorelease pool that this guards against does not exist on Linux.
#if os(macOS)
import Darwin
import XCTest
@testable import HttpDownloadCore

/// Joining parts must not keep the copied data in memory (iOS ends an app that does so with a file of a few GB).
final class AssemblyMemoryTests: XCTestCase {
    private func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
    }

    func testMemoryDoesNotGrowWithTheFileSize() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("asm-mem-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let block = Data(repeating: 0xA5, count: 1 << 20)
        let blocksPerPart = 128
        var parts: [AssemblyPart] = []
        for index in 0..<3 {
            let url = root.appendingPathComponent("part-\(index)")
            XCTAssertTrue(fm.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            for _ in 0..<blocksPerPart { try handle.write(contentsOf: block) }
            try handle.close()
            parts.append(AssemblyPart(url: url, expectedLength: Int64(blocksPerPart) << 20))
        }
        let total = Int64(3 * blocksPerPart) << 20

        let before = footprint()
        let out = try FileAssembler().assemble(parts: parts, expectedTotal: total, finalDirectory: root.appendingPathComponent("out"),
                                               desiredFilename: "big.bin", workDirectory: root.appendingPathComponent("work"))
        let growth = footprint() - before

        print("assembly of \(total >> 20) MiB grew the memory footprint by \(growth >> 20) MiB")
        XCTAssertGreaterThan(before, 0)
        XCTAssertLessThan(growth, 160 << 20)
        XCTAssertEqual((try fm.attributesOfItem(atPath: out.path)[.size] as? NSNumber)?.int64Value, total)
    }
}
#endif
