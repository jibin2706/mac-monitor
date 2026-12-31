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
    var cpu: Double
    /// Physical footprint in bytes (the number Activity Monitor's Memory column shows).
    var memory: UInt64
    /// Bytes read from plus written to disk per second over the sample interval.
    let diskRate: Double
    /// False when the counters couldn't be read (another user's process,
    /// such as a root daemon). The three figures above are then zero for
    /// want of a number, not because the process is idle. `OtherUsersSampler`
    /// can fill in the first two, and sets this when it does.
    var measured: Bool

    /// Set for something run from a shell (a dev server, a build, a script):
    /// the name of the command, which gets its own group instead of
    /// disappearing into the terminal or editor it was typed in.
    var command: String?
    /// The folder that command was run in ("" when unknown), which is what
    /// tells one project's dev server from another's.
    var commandFolder = ""
    /// Plain-English name of the group this process rolls up into, e.g.
    /// "Visual Studio Code" or "node in my-api (via Terminal)".
    var groupName = ""
    /// Executable path that represents the group; used for its icon.
    var groupPath = ""

    var id: Int32 { pid }
    var groupKey: GroupKey {
        GroupKey(responsiblePid: responsiblePid, command: command, folder: commandFolder)
    }
}

struct GroupKey: Hashable {
    let responsiblePid: Int32
    let command: String?
    /// Full path of the folder a shell command was run in; "" for an app.
    var folder = ""
}

/// Processes rolled up under the app responsible for them, or under the
/// shell command that started them.
struct ProcessGroup: Identifiable {
    let key: GroupKey
    let name: String
    let path: String
    let cpu: Double
    let memory: UInt64
    let diskRate: Double
    /// False when none of the members could be read, so the totals say nothing.
    let measured: Bool
    var members: [ProcessSample]

    var id: GroupKey { key }

    /// A shell command's name without its "(via Terminal)", for where
    /// there is no room for all of it; an app's name as it is.
    var shortName: String {
        guard key.command != nil, let via = name.range(of: " (via ", options: .backwards) else { return name }
        return String(name[..<via.lowerBound])
    }

    /// Unsorted; members keep their input order.
    static func grouping(_ processes: [ProcessSample]) -> [ProcessGroup] {
        Dictionary(grouping: processes, by: \.groupKey).map { key, members in
            var cpu = 0.0
            var memory: UInt64 = 0
            var diskRate = 0.0
            var measured = false
            for m in members {
                cpu += m.cpu
                memory += m.memory
                diskRate += m.diskRate
                measured = measured || m.measured
            }
            return ProcessGroup(
                key: key, name: members[0].groupName, path: members[0].groupPath,
                cpu: cpu, memory: memory, diskRate: diskRate, measured: measured, members: members)
        }
    }
}

extension String {
    /// The app an executable is part of, by its path: the outermost one, so
    /// "/Applications/Foo.app" for a helper nested in Foo's frameworks. Nil
    /// for bare binaries and daemons.
    var enclosingApp: String? {
        range(of: ".app/").map { String(self[..<$0.upperBound].dropLast()) }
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

    /// What almost never changes over a process's life, resolved once per pid
    /// and pruned to live pids each sample (a recycled pid is re-resolved
    /// because it drops out of the list when the old process dies). This is
    /// what makes sampling cheap enough to run in the background: a
    /// steady-state pass is one syscall per readable process and none for
    /// the rest. The two things that do change, a pid exec'ing a different
    /// program and an app quitting from under its helpers, are both spotted
    /// without further syscalls (see `sample`).
    private struct Identity {
        let name: String
        let path: String
        /// Outermost enclosing .app ("" for bare binaries and daemons).
        let bundlePath: String
        var responsiblePid: Int32
        /// As of when the pid was first seen; 0 when unknown.
        let parentPid: Int32
        let isShell: Bool
        /// For a shim, the tool it was asked for ("node"); nil for
        /// everything else, which runs under the name it was started by.
        let typedName: String?
        /// Working directory, looked up only once the process turns out to
        /// be the root of a shell command; nil until then.
        var folder: String?
        /// The executable's UUID, which arrives with the counters; nil until
        /// they have been read once.
        var image: UUID?
        /// False for other users' processes (root daemons etc.), whose
        /// counters can't be read without privileges.
        var readable: Bool
    }
    private var identities: [Int32: Identity] = [:]
    private var appNames: [String: String] = [:]

    /// Version managers' stand-ins: one executable that every tool's name
    /// links to, which stays running as the parent of the real tool. Typing
    /// `node` or `pnpm` starts this, so it is the command as far as the
    /// process tree goes, and would lend every command its own name.
    /// (Shims that hand their pid over to the tool need no entry: they are
    /// renamed like anything else that execs.)
    private let shims: Set<String>

    /// - Parameter shims: tests name an executable that every machine has.
    init(shims: Set<String> = ["volta-shim"]) {
        self.shims = shims
    }

    private static let shells: Set<String> = [
        "zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "pwsh", "xonsh", "elvish",
    ]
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
        let live = Set(pids[..<pidCount])

        var results: [ProcessSample] = []
        results.reserveCapacity(pidCount)
        var counters: [Int32: (cpuNs: UInt64, diskBytes: UInt64)] = [:]
        counters.reserveCapacity(pidCount)
        var seen: [Int32: Identity] = [:]
        seen.reserveCapacity(pidCount)

        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }

            var identity = identities[pid] ?? resolveIdentity(of: pid)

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
                    // A different executable under a pid already seen: it
                    // exec'd another program (a wrapper script handing over
                    // to what it wraps), so its name and path are out of date.
                    let image = UUID(uuid: usage.ri_uuid)
                    if identity.image != image {
                        if identity.image != nil { identity = resolveIdentity(of: pid) }
                        identity.image = image
                    }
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
            // Its app has quit. The system now holds the process responsible
            // for itself, and keeping the dead pid would aim "Quit" at nothing.
            if !live.contains(identity.responsiblePid) { identity.responsiblePid = pid }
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
                cpu: cpuPercent, memory: footprint, diskRate: diskRate, measured: haveInfo))
        }

        // Group naming needs every identity resolved, hence a second pass.
        // A command's label is worked out once, not once per process in it.
        var commands: [Int32: (name: String, folder: String, groupName: String, path: String)] = [:]
        for i in results.indices {
            let sample = results[i]
            let leader = seen[sample.responsiblePid] ?? seen[sample.pid]!
            let leaderName = appName(for: leader)
            if let rootPid = commandRoot(of: sample.pid, in: seen), var root = seen[rootPid] {
                if commands[rootPid] == nil {
                    if root.folder == nil {
                        root.folder = Self.workingDirectory(of: rootPid)
                        seen[rootPid] = root
                    }
                    let folder = root.folder ?? ""
                    let place = Self.folderLabel(folder).map { " in \($0)" } ?? ""
                    let name = root.typedName ?? root.name
                    commands[rootPid] = (name, folder, "\(name)\(place) (via \(leaderName))", root.path)
                }
                let command = commands[rootPid]!
                results[i].command = command.name
                results[i].commandFolder = command.folder
                results[i].groupName = command.groupName
                results[i].groupPath = command.path
            } else {
                results[i].groupName = leaderName
                results[i].groupPath = leader.path
            }
        }

        prevCounters = counters
        identities = seen
        return results
    }

    private func resolveIdentity(of pid: Int32) -> Identity {
        let (name, path) = nameAndPath(for: pid)
        var responsible = responsibleFor?(pid) ?? pid
        if responsible <= 1 { responsible = pid }  // launchd/unknown: stand alone
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let parent = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size ? Int32(bsd.pbi_ppid) : 0
        return Identity(
            name: name, path: path, bundlePath: path.enclosingApp ?? "", responsiblePid: responsible,
            parentPid: parent, isShell: Self.shells.contains(name),
            typedName: shims.contains(name) ? Self.typedName(of: pid) : nil,
            folder: nil, image: nil, readable: true)
    }

    /// The pid of the command a process belongs to if it was started from a
    /// shell: the nearest ancestor-or-self whose parent is a shell, without
    /// leaving the responsible app's group. Shells themselves, and
    /// everything an app spawned directly (helpers, renderers, language
    /// servers), return nil and stay with the app.
    private func commandRoot(of pid: Int32, in all: [Int32: Identity]) -> Int32? {
        guard var current = all[pid], !current.isShell else { return nil }
        var currentPid = pid
        for _ in 0..<32 {
            guard current.parentPid > 1,
                  let parent = all[current.parentPid],
                  parent.responsiblePid == current.responsiblePid else { return nil }
            if parent.isShell { return currentPid }
            currentPid = current.parentPid
            current = parent
        }
        return nil
    }

    /// As of now; "" when it can't be read. A process may move elsewhere
    /// later, but dev servers, builds and scripts stay where they started.
    private static func workingDirectory(of pid: Int32) -> String {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return "" }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    private static let home = NSHomeDirectory()

    /// What a group's name says about where its command was run: the
    /// folder's own name. Nothing for the home folder or the root, which
    /// are where commands that belong to no project get typed.
    static func folderLabel(_ folder: String) -> String? {
        guard !folder.isEmpty, folder != "/", folder != home else { return nil }
        return (folder as NSString).lastPathComponent
    }

    /// "Visual Studio Code" rather than "Code": the bundle's display name
    /// for apps, the executable name for everything else.
    private func appName(for identity: Identity) -> String {
        guard !identity.bundlePath.isEmpty else { return identity.name }
        if let cached = appNames[identity.bundlePath] { return cached }
        var name = FileManager.default.displayName(atPath: identity.bundlePath)
        if name.hasSuffix(".app") { name.removeLast(4) }
        if name.isEmpty { name = identity.name }
        appNames[identity.bundlePath] = name
        return name
    }

    private func nameAndPath(for pid: Int32) -> (name: String, path: String) {
        var pathBuf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &pathBuf, 4096) > 0 {
            let path = String(cString: pathBuf)
            if let last = path.split(separator: "/").last, !last.isEmpty {
                // Tools installed as versioned files behind a symlink resolve
                // to a bare version number ("2.1.358"); what was actually
                // typed ("claude") survives as argv[0].
                if last.first?.isNumber == true, let typed = Self.typedName(of: pid) {
                    return (typed, path)
                }
                return (String(last), path)
            }
        }
        var nameBuf = [CChar](repeating: 0, count: 64)
        if proc_name(pid, &nameBuf, 64) > 0 {
            return (String(cString: nameBuf), "")
        }
        return ("pid \(pid)", "")
    }

    /// The name a process was started by, which is the link's when it was
    /// reached through one, where the executable's path is the target's.
    private static func typedName(of pid: Int32) -> String? {
        argv0(of: pid)?.split(separator: "/").last.map { String($0) }
    }

    private static func argv0(of pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }

        // Layout: argc, executable path, NUL padding, argv[0], argv[1], ...
        var i = MemoryLayout<Int32>.size
        while i < size, buffer[i] != 0 { i += 1 }
        while i < size, buffer[i] == 0 { i += 1 }
        let start = i
        while i < size, buffer[i] != 0 { i += 1 }
        guard i > start else { return nil }
        return String(decoding: buffer[start..<i], as: UTF8.self)
    }
}
