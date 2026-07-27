import Darwin
import Foundation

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

/// Reads whole-machine memory and CPU figures from the Mach host APIs.
final class SystemStats {
    private var prevTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?

    func memory() -> MemoryStats {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return MemoryStats() }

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

        let ticks = (
            user: UInt64(info.cpu_ticks.0),
            system: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3))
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
