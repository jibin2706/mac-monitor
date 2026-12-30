import Darwin
import Foundation
import IOKit

struct MemoryStats {
    var total: UInt64 = 0
    var used: UInt64 = 0
    var available: UInt64 = 0
    var appMemory: UInt64 = 0
    var wired: UInt64 = 0
    var compressed: UInt64 = 0
    /// Truly unused pages (vm_stat's "Pages free") — small by design on macOS;
    /// `available` additionally counts instantly-reclaimable memory.
    var free: UInt64 = 0

    var usedFraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
}

struct CPUStats {
    var user: Double = 0
    var system: Double = 0
    var idle: Double = 100

    var total: Double { user + system }
}

/// The kernel's own verdict on memory, as opposed to how full RAM looks:
/// a Mac can sit at 90% "used" under normal pressure, or thrash at 70%.
enum PressureLevel: Int, Codable, Comparable, CaseIterable {
    case normal = 1
    case warning = 2
    case critical = 4

    static func < (a: PressureLevel, b: PressureLevel) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }
}

extension ProcessInfo.ThermalState {
    var label: String {
        switch self {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }
}

/// The "why does it feel slow" signals that raw CPU/RAM percentages miss.
/// Rates are bytes per second over the interval since the previous sample.
struct HealthStats {
    var pressure: PressureLevel = .normal
    var swapUsed: UInt64 = 0
    var swapInRate: Double = 0
    var swapOutRate: Double = 0
    var thermal: ProcessInfo.ThermalState = .nominal
    /// Whole-machine disk throughput, all physical and virtual block devices.
    var diskReadRate: Double = 0
    var diskWriteRate: Double = 0
}

/// Reads whole-machine memory and CPU figures from the Mach host APIs.
final class SystemStats {
    private var prevTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?
    private var prevCounters: (ns: UInt64, swapIn: UInt64, swapOut: UInt64, diskRead: UInt64, diskWrite: UInt64)?

    private func vmStatistics() -> vm_statistics64_data_t? {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? vm : nil
    }

    /// Returns rates over the interval since the previous call (first call returns zero rates).
    func health() -> HealthStats {
        var health = HealthStats()

        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 {
            health.pressure = PressureLevel(rawValue: Int(level)) ?? .normal
        }

        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            health.swapUsed = swap.xsu_used
        }

        health.thermal = ProcessInfo.processInfo.thermalState

        let pageSize = UInt64(vm_kernel_page_size)
        let vm = vmStatistics()
        let disk = Self.diskBytes()
        let now = (
            ns: DispatchTime.now().uptimeNanoseconds,
            swapIn: (vm?.swapins ?? 0) * pageSize,
            swapOut: (vm?.swapouts ?? 0) * pageSize,
            diskRead: disk.read,
            diskWrite: disk.written)
        defer { prevCounters = now }
        guard let prev = prevCounters, now.ns > prev.ns else { return health }

        let seconds = Double(now.ns - prev.ns) / 1e9
        // A counter can go backwards (a disk was ejected); report zero rather than garbage.
        func rate(_ current: UInt64, _ previous: UInt64) -> Double {
            current >= previous ? Double(current - previous) / seconds : 0
        }
        health.swapInRate = rate(now.swapIn, prev.swapIn)
        health.swapOutRate = rate(now.swapOut, prev.swapOut)
        health.diskReadRate = rate(now.diskRead, prev.diskRead)
        health.diskWriteRate = rate(now.diskWrite, prev.diskWrite)
        return health
    }

    /// Cumulative bytes read/written across every block storage driver —
    /// the same IOKit counters `iostat` reads; needs no privileges.
    private static func diskBytes() -> (read: UInt64, written: UInt64) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS
        else { return (0, 0) }
        defer { IOObjectRelease(iterator) }

        var read: UInt64 = 0
        var written: UInt64 = 0
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { break }
            defer { IOObjectRelease(entry) }
            guard let stats = IORegistryEntryCreateCFProperty(
                entry, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { continue }
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            written += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        return (read, written)
    }

    func memory() -> MemoryStats {
        guard let vm = vmStatistics() else { return MemoryStats() }

        let pageSize = UInt64(vm_kernel_page_size)
        let total = ProcessInfo.processInfo.physicalMemory

        // Same definition Activity Monitor uses:
        // used = app memory (anonymous minus purgeable) + wired + compressed
        let appPages = UInt64(vm.internal_page_count) - min(UInt64(vm.internal_page_count), UInt64(vm.purgeable_count))
        let appMemory = appPages * pageSize
        let wired = UInt64(vm.wire_count) * pageSize
        let compressed = UInt64(vm.compressor_page_count) * pageSize
        let used = min(appMemory + wired + compressed, total)
        let freePages = UInt64(vm.free_count) - min(UInt64(vm.free_count), UInt64(vm.speculative_count))

        return MemoryStats(
            total: total,
            used: used,
            available: total - used,
            appMemory: appMemory,
            wired: wired,
            compressed: compressed,
            free: freePages * pageSize)
    }

    /// Returns usage over the interval since the previous call (first call returns idle).
    func cpu() -> CPUStats {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return CPUStats() }

        // Kept at the kernel's 32 bits: these counters wrap after weeks of
        // uptime, and `&-` only gives the right difference at their own width.
        let ticks = (
            user: info.cpu_ticks.0,
            system: info.cpu_ticks.1,
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3)
        defer { prevTicks = ticks }
        guard let prev = prevTicks else { return CPUStats() }

        let user = Double(ticks.user &- prev.user) + Double(ticks.nice &- prev.nice)
        let system = Double(ticks.system &- prev.system)
        let idle = Double(ticks.idle &- prev.idle)
        let totalDelta = user + system + idle
        guard totalDelta > 0 else { return CPUStats() }

        return CPUStats(
            user: user / totalDelta * 100,
            system: system / totalDelta * 100,
            idle: idle / totalDelta * 100)
    }
}
