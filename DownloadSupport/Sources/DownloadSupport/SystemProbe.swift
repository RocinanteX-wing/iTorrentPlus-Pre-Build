import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Facts about the process and the device, for the log.
public enum SystemProbe {
    /// The app's memory footprint (the number iOS compares with its limit), or nil where it cannot be read.
    public static func memoryFootprint() -> Int64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : nil
        #else
        return nil
        #endif
    }

    /// The hardware identifier, e.g. `iPhone15,4`.
    public static var modelIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    public static func megabytes(_ bytes: Int64) -> String { "\(bytes >> 20) MB" }
}

/// Picks the moments worth a log line out of frequent memory readings: every new 100 MB step upwards. Falling back by two
/// steps arms it again, so a second climb is logged too.
public struct MemoryStepDetector: Sendable {
    private let step: Int64
    private var reported: Int64 = 0

    public init(step: Int64 = 100 << 20) { self.step = step }

    public mutating func shouldReport(_ bytes: Int64) -> Bool {
        let level = bytes / step
        if level > reported {
            reported = level
            return true
        }
        if level <= reported - 2 { reported = level }
        return false
    }
}
