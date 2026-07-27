import Darwin
import Foundation

struct ProcessSample: Identifiable {
    let pid: Int32
    /// The app-level process this one belongs to (Chrome helpers → Chrome).
    /// Equal to `pid` for standalone processes.
    let responsiblePid: Int32
    let name: String
    /// Full executable path ("" when unreadable); used for icon lookup.
    let path: String
    /// Percent of total machine CPU over the sample interval (100 = all cores
    /// busy), so process figures sum to the same scale as the header gauge.
    let cpu: Double
    /// Physical footprint in bytes (the number Activity Monitor's Memory column shows).
    let memory: UInt64

    var id: Int32 { pid }
}

/// Same relationship Activity Monitor groups by; private but stable API,
/// resolved at runtime so a missing symbol degrades to no grouping.
private let responsibleFor: (@convention(c) (pid_t) -> pid_t)? = {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */,
                          "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) (pid_t) -> pid_t).self)
}()

/// Flat per-process sampler — every PID is its own row, nothing is grouped
/// under a parent application the way Activity Monitor does it.
final class ProcessSampler {
    private var prevCPUTimeNs: [Int32: UInt64] = [:]
    private var prevSampleNs: UInt64 = 0
    /// pid → (name, path), pruned to live pids each sample. Saves two
    /// syscalls + string parsing per process per cycle; a recycled pid is
    /// re-resolved because it drops out of the list when the old process dies.
    private var nameCache: [Int32: (name: String, path: String)] = [:]
    private let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    private func machToNs(_ t: UInt64) -> UInt64 {
        t * UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    private let coreCount = Double(ProcessInfo.processInfo.activeProcessorCount)

    func sample() -> [ProcessSample] {
        let nowNs = machToNs(mach_absolute_time())
        let elapsedNs = prevSampleNs > 0 ? nowNs - prevSampleNs : 0
        prevSampleNs = nowNs

        let maxPids = 8192
        var pids = [Int32](repeating: 0, count: maxPids)
        let byteCount = proc_listallpids(&pids, Int32(maxPids * MemoryLayout<Int32>.size))
        guard byteCount > 0 else { return [] }
        let pidCount = Int(byteCount)

        var results: [ProcessSample] = []
        results.reserveCapacity(pidCount)
        var seenTimes: [Int32: UInt64] = [:]
        seenTimes.reserveCapacity(pidCount)

        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }

            var cpuTimeNs: UInt64 = 0
            var footprint: UInt64 = 0
            var haveInfo = false

            var usage = rusage_info_current()
            let kr = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                }
            }
            if kr == 0 {
                cpuTimeNs = machToNs(usage.ri_user_time + usage.ri_system_time)
                footprint = usage.ri_phys_footprint
                haveInfo = true
            } else {
                var ti = proc_taskinfo()
                let n = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, Int32(MemoryLayout<proc_taskinfo>.size))
                if n == Int32(MemoryLayout<proc_taskinfo>.size) {
                    cpuTimeNs = machToNs(ti.pti_total_user + ti.pti_total_system)
                    footprint = ti.pti_resident_size
                    haveInfo = true
                }
            }
            // Stats calls fail for other users' processes (root daemons etc.)
            // without privileges — keep the row so the listing stays complete.
            var cpuPercent = 0.0
            if haveInfo {
                seenTimes[pid] = cpuTimeNs
                if elapsedNs > 0, let prev = prevCPUTimeNs[pid], cpuTimeNs >= prev {
                    cpuPercent = Double(cpuTimeNs - prev) / (Double(elapsedNs) * coreCount) * 100
                }
            }

            var responsible = responsibleFor?(pid) ?? pid
            if responsible <= 1 { responsible = pid }  // launchd/unknown: stand alone

            let (name, path) = nameCache[pid] ?? {
                let resolved = nameAndPath(for: pid)
                nameCache[pid] = resolved
                return resolved
            }()
            results.append(ProcessSample(
                pid: pid, responsiblePid: responsible,
                name: name, path: path, cpu: cpuPercent, memory: footprint))
        }

        prevCPUTimeNs = seenTimes
        let livePids = Set(results.map(\.pid))
        nameCache = nameCache.filter { livePids.contains($0.key) }
        return results
    }

    private func nameAndPath(for pid: Int32) -> (name: String, path: String) {
        var pathBuf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &pathBuf, 4096) > 0 {
            let path = String(cString: pathBuf)
            if let last = path.split(separator: "/").last, !last.isEmpty {
                return (String(last), path)
            }
        }
        var nameBuf = [CChar](repeating: 0, count: 64)
        if proc_name(pid, &nameBuf, 64) > 0 {
            return (String(cString: nameBuf), "")
        }
        return ("pid \(pid)", "")
    }
}
