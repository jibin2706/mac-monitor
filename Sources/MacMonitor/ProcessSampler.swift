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
    /// Bytes read from plus written to disk per second over the sample interval.
    let diskRate: Double

    var id: Int32 { pid }
}

/// Processes rolled up under the app responsible for them.
struct ProcessGroup: Identifiable {
    let key: Int32
    let name: String
    let path: String
    let cpu: Double
    let memory: UInt64
    let diskRate: Double
    var members: [ProcessSample]

    var id: Int32 { key }

    /// Unsorted; members keep their input order.
    static func grouping(_ processes: [ProcessSample]) -> [ProcessGroup] {
        Dictionary(grouping: processes, by: \.responsiblePid).map { key, members in
            // Name the group after the responsible (app) process itself; if it
            // was filtered out / is gone, fall back to the biggest member.
            let leader = members.first { $0.pid == key }
                ?? members.max { $0.memory < $1.memory }!
            var cpu = 0.0
            var memory: UInt64 = 0
            var diskRate = 0.0
            for m in members {
                cpu += m.cpu
                memory += m.memory
                diskRate += m.diskRate
            }
            return ProcessGroup(
                key: key, name: leader.name, path: leader.path,
                cpu: cpu, memory: memory, diskRate: diskRate, members: members)
        }
    }
}

/// Same relationship Activity Monitor groups by; private but stable API,
/// resolved at runtime so a missing symbol degrades to no grouping.
private let responsibleFor: (@convention(c) (pid_t) -> pid_t)? = {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */,
                          "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) (pid_t) -> pid_t).self)
}()

/// Per-process sampler: one `ProcessSample` per PID, each tagged with the
/// app responsible for it so callers can roll them up (`ProcessGroup`).
final class ProcessSampler {
    private var prevCounters: [Int32: (cpuNs: UInt64, diskBytes: UInt64)] = [:]
    private var prevSampleNs: UInt64 = 0

    /// What never changes over a process's life, resolved once per pid and
    /// pruned to live pids each sample (a recycled pid is re-resolved because
    /// it drops out of the list when the old process dies). This is what
    /// makes sampling cheap enough to run in the background: a steady-state
    /// pass is one syscall per readable process and none for the rest.
    private struct Identity {
        let name: String
        let path: String
        let responsiblePid: Int32
        /// False for other users' processes (root daemons etc.), whose
        /// counters can't be read without privileges.
        var readable: Bool
    }
    private var identities: [Int32: Identity] = [:]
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
        var counters: [Int32: (cpuNs: UInt64, diskBytes: UInt64)] = [:]
        counters.reserveCapacity(pidCount)
        var seen: [Int32: Identity] = [:]
        seen.reserveCapacity(pidCount)

        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }

            var identity = identities[pid] ?? {
                let (name, path) = nameAndPath(for: pid)
                var responsible = responsibleFor?(pid) ?? pid
                if responsible <= 1 { responsible = pid }  // launchd/unknown: stand alone
                return Identity(name: name, path: path, responsiblePid: responsible, readable: true)
            }()

            var cpuTimeNs: UInt64 = 0
            var diskBytes: UInt64 = 0
            var footprint: UInt64 = 0
            var haveInfo = false

            if identity.readable {
                var usage = rusage_info_current()
                let kr = withUnsafeMutablePointer(to: &usage) {
                    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, $0)
                    }
                }
                if kr == 0 {
                    cpuTimeNs = machToNs(usage.ri_user_time + usage.ri_system_time)
                    diskBytes = usage.ri_diskio_bytesread + usage.ri_diskio_byteswritten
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
                // Permission failures are permanent; stop asking. Anything
                // else (the process just exited) sorts itself out next pass.
                if !haveInfo, errno == EPERM { identity.readable = false }
            }
            seen[pid] = identity

            // Unreadable processes keep a row so the listing stays complete.
            var cpuPercent = 0.0
            var diskRate = 0.0
            if haveInfo {
                counters[pid] = (cpuTimeNs, diskBytes)
                if elapsedNs > 0, let prev = prevCounters[pid] {
                    if cpuTimeNs >= prev.cpuNs {
                        cpuPercent = Double(cpuTimeNs - prev.cpuNs) / (Double(elapsedNs) * coreCount) * 100
                    }
                    if diskBytes >= prev.diskBytes {
                        diskRate = Double(diskBytes - prev.diskBytes) / (Double(elapsedNs) / 1e9)
                    }
                }
            }

            results.append(ProcessSample(
                pid: pid, responsiblePid: identity.responsiblePid,
                name: identity.name, path: identity.path,
                cpu: cpuPercent, memory: footprint, diskRate: diskRate))
        }

        prevCounters = counters
        identities = seen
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
