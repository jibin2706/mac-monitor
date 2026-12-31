import Darwin
import Foundation

/// CPU and memory of the processes this app isn't allowed to read: other
/// users', which mostly means root daemons such as mds_stores or backupd.
///
/// `ps` is allowed to, being setuid root, so it is asked. A run costs some
/// 15 ms of CPU however few processes it is asked about, as much again as
/// sampling everything else, and holds up the main thread for that long or,
/// started cold, up to three times it. That is why the monitor only calls
/// this while the load it can't put a name to is high. The kernel itself is
/// not a process `ps` lists, so its share stays unnamed.
final class OtherUsersSampler {
    struct Counters: Equatable {
        /// User plus system time since the process started.
        let cpuSeconds: Double
        /// Resident size in bytes: the nearest `ps` has to a footprint.
        let memory: UInt64
    }

    /// What one run of `ps` said.
    struct Reading {
        let uptimeNs: UInt64
        let processes: [Int32: Counters]

        /// Percent of total machine CPU `pid` used since `earlier`; nil if
        /// it wasn't running then.
        func cpu(of pid: Int32, since earlier: Reading, cores: Int) -> Double? {
            guard let now = processes[pid], let before = earlier.processes[pid],
                  now.cpuSeconds >= before.cpuSeconds, uptimeNs > earlier.uptimeNs else { return nil }
            let seconds = Double(uptimeNs - earlier.uptimeNs) / 1e9
            return (now.cpuSeconds - before.cpuSeconds) / (seconds * Double(max(1, cores))) * 100
        }
    }

    /// A reading older than this says nothing about the last few seconds.
    /// Two samples of a calm machine are ten seconds apart.
    private static let maxBaselineAge: UInt64 = 15_000_000_000

    private var previous: Reading?
    private let cores = ProcessInfo.processInfo.activeProcessorCount

    /// Gives the samples that couldn't be read the figures `ps` has for
    /// them, measured since the previous call, and returns the CPU that
    /// accounts for. The first call after a pause fills in nothing: it is
    /// what the next one measures from.
    func fill(_ samples: inout [ProcessSample]) -> Double {
        guard let output = Self.ps() else { return 0 }
        let reading = Reading(uptimeNs: DispatchTime.now().uptimeNanoseconds, processes: Self.parse(output))
        defer { previous = reading }
        guard let previous, reading.uptimeNs - previous.uptimeNs <= Self.maxBaselineAge else { return 0 }

        var named = 0.0
        for i in samples.indices where !samples[i].measured {
            let pid = samples[i].pid
            guard let cpu = reading.cpu(of: pid, since: previous, cores: cores),
                  let memory = reading.processes[pid]?.memory else { continue }
            samples[i].cpu = cpu
            samples[i].memory = memory
            samples[i].measured = true
            named += cpu
        }
        return named
    }

    /// One process per line: pid, CPU time as minutes:seconds.hundredths
    /// (longer-lived ones as hours:minutes:seconds), resident kilobytes.
    static func parse(_ output: String) -> [Int32: Counters] {
        var result: [Int32: Counters] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = Int32(fields[0]), let kilobytes = UInt64(fields[2]) else { continue }
            var seconds = 0.0
            var valid = true
            for part in fields[1].split(separator: ":") {
                guard let value = Double(part) else { valid = false; break }
                seconds = seconds * 60 + value
            }
            if valid { result[pid] = Counters(cpuSeconds: seconds, memory: kilobytes * 1024) }
        }
        return result
    }

    /// Runs `ps` and waits for it, without a run loop: Foundation's
    /// `Process` waits by spinning one, which would let a timer or a click
    /// in halfway through a refresh.
    private static func ps() -> String? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        // Nothing else of this app's is open in the child.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        // One -o each: after "=", a comma would be taken as part of a heading.
        let words = ["/bin/ps", "-ax", "-o", "pid=", "-o", "time=", "-o", "rss="]
        var arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        // A fixed locale, so the decimal point in the times is a point.
        var environment: [UnsafeMutablePointer<CChar>?] = [strdup("LC_ALL=C"), nil]
        defer {
            arguments.forEach { free($0) }
            environment.forEach { free($0) }
        }

        var child: pid_t = 0
        let spawned = posix_spawn(&child, "/bin/ps", &actions, &attributes, &arguments, &environment) == 0
        close(fds[1])
        defer { close(fds[0]) }
        guard spawned else { return nil }

        // It answers within some 50 ms. Should it ever not, give up
        // rather than leave the menu bar item frozen.
        var output = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var finished = false
        while !finished {
            var poller = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 1000)
            if ready == 0 {
                kill(child, SIGKILL)
                break
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            let count = read(fds[0], &buffer, buffer.count)
            if count > 0 {
                output.append(contentsOf: buffer[..<count])
            } else if count == 0 {
                finished = true
            } else if errno != EINTR {
                break
            }
        }
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1, errno == EINTR {}
        guard finished, status == 0 else { return nil }
        return String(decoding: output, as: UTF8.self)
    }
}
