import Foundation

/// A reason the machine counts as "slow right now", or in the case of a
/// runaway process, as busy with something nobody is waiting for.
enum Trigger: String, Codable, CaseIterable {
    case cpu = "CPU"
    case pressure = "Memory pressure"
    case swap = "Swap"
    case thermal = "Thermal"
    case runaway = "Runaway process"

    static let cpuPercent = 80.0
    static let swapBytesPerSecond = 2.0 * 1_048_576

    static func active(in entry: HistoryEntry) -> Set<Trigger> {
        var set: Set<Trigger> = []
        if entry.cpu >= cpuPercent { set.insert(.cpu) }
        if entry.health.pressure > .normal { set.insert(.pressure) }
        if entry.health.swapInRate + entry.health.swapOutRate >= swapBytesPerSecond { set.insert(.swap) }
        if entry.health.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue { set.insert(.thermal) }
        if !entry.runaways.isEmpty { set.insert(.runaway) }
        return set
    }
}

/// One slowdown, summarised: what tripped, how bad it got, and who was
/// using the machine at the time. One of these is one line in the log.
struct Incident: Codable, Identifiable {
    let start: Date
    let duration: TimeInterval
    let triggers: [Trigger]
    let peakCPU: Double
    let peakPressure: String
    let peakThermal: String
    let swapUsed: UInt64
    /// Peak swap in + out, bytes per second.
    let peakSwapRate: Double
    /// Peak disk read + write, bytes per second.
    let peakDiskRate: Double
    /// Average machine CPU that no readable process accounts for (kernel,
    /// root daemons); high values point at something this app can't name.
    let unattributedCPU: Double
    /// Averaged over the incident (memory is the peak), worst first.
    let culprits: [Culprit]
    /// The groups that held a runaway process, longest-running first.
    /// Absent from lines logged for any other reason.
    var runaways: [String]? = nil

    var id: Date { start }

    var headline: String {
        var parts: [String] = []
        for trigger in triggers {
            switch trigger {
            case .cpu: parts.append(String(format: "CPU %.0f%%", peakCPU))
            case .pressure: parts.append("memory pressure \(peakPressure.lowercased())")
            case .swap: parts.append("swapping \(SystemMonitor.rate(peakSwapRate))")
            case .thermal: parts.append("thermal \(peakThermal.lowercased())")
            case .runaway: parts.append("runaway process: " + (runaways ?? []).joined(separator: ", "))
            }
        }
        return parts.joined(separator: " · ")
    }

    var durationText: String { Self.text(forDuration: duration) }

    static func text(forDuration duration: TimeInterval) -> String {
        if duration < 90 { return String(format: "%.0f s", duration) }
        if duration < 7200 { return String(format: "%.0f min", duration / 60) }
        let minutes = Int((duration / 60).rounded())
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// A long slowdown is logged in chunks (see `IncidentRecorder.maxTicks`).
/// This is what puts them back together for reading.
extension Incident {
    var end: Date { start.addingTimeInterval(duration) }

    /// True when `next` picks up where this one stopped. Chunks of one
    /// slowdown sit at most a tick apart; two separate slowdowns are at
    /// least two ticks apart, since that is how long calm must last to end one.
    func isContinued(by next: Incident) -> Bool {
        abs(next.start.timeIntervalSince(end)) <= SystemMonitor.refreshInterval * 1.5
    }

    /// The two as one slowdown: peaks are the higher of each, averages are
    /// weighted by how long each part lasted.
    func merged(with next: Incident) -> Incident {
        let total = max(duration + next.duration, 1)
        let mine = duration / total
        let theirs = next.duration / total

        var byName: [String: (cpu: Double, memory: UInt64, disk: Double)] = [:]
        for (culprits, weight) in [(culprits, mine), (next.culprits, theirs)] {
            for c in culprits {
                var sum = byName[c.name] ?? (0, 0, 0)
                sum.cpu += c.cpu * weight
                sum.memory = max(sum.memory, c.memory)
                sum.disk += c.diskRate * weight
                byName[c.name] = sum
            }
        }
        let triggers = Trigger.allCases.filter { self.triggers.contains($0) || next.triggers.contains($0) }
        let runaways = (self.runaways ?? []) + (next.runaways ?? []).filter { !(self.runaways ?? []).contains($0) }
        return Incident(
            start: start,
            duration: next.end.timeIntervalSince(start).rounded(),
            triggers: triggers,
            peakCPU: max(peakCPU, next.peakCPU),
            peakPressure: Self.worse(peakPressure, next.peakPressure, of: PressureLevel.allCases.map(\.label)),
            peakThermal: Self.worse(peakThermal, next.peakThermal,
                                    of: [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical].map(\.label)),
            swapUsed: max(swapUsed, next.swapUsed),
            peakSwapRate: max(peakSwapRate, next.peakSwapRate),
            peakDiskRate: max(peakDiskRate, next.peakDiskRate),
            unattributedCPU: round1(unattributedCPU * mine + next.unattributedCPU * theirs),
            culprits: Self.ranked(
                byName.map { Culprit(name: $0.key, cpu: round1($0.value.cpu),
                                     memory: $0.value.memory, diskRate: $0.value.disk.rounded()) },
                for: triggers),
            runaways: runaways.isEmpty ? nil : runaways)
    }

    /// Oldest first, in and out.
    static func coalesced(_ incidents: [Incident]) -> [Incident] {
        var result: [Incident] = []
        for incident in incidents {
            if let last = result.last, last.isContinued(by: incident) {
                result[result.count - 1] = last.merged(with: incident)
            } else {
                result.append(incident)
            }
        }
        return result
    }

    /// The five that mattered, by what the slowdown was about: memory for
    /// pressure/swap, CPU otherwise, where big-but-idle apps are just noise
    /// and are dropped.
    static func ranked(_ culprits: [Culprit], for triggers: [Trigger]) -> [Culprit] {
        let memoryIncident = Set(triggers).isDisjoint(with: [.cpu, .thermal, .runaway])
        return Array(culprits
            .filter { memoryIncident || $0.cpu >= 1 }
            .sorted {
                memoryIncident ? ($0.memory, $1.name) > ($1.memory, $0.name) : ($0.cpu, $1.name) > ($1.cpu, $0.name)
            }
            .prefix(5))
    }

    /// - Parameter order: the labels from mildest to most severe.
    private static func worse(_ a: String, _ b: String, of order: [String]) -> String {
        (order.firstIndex(of: b) ?? -1) > (order.firstIndex(of: a) ?? -1) ? b : a
    }
}

private func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }

/// Watches the stream of history entries and, when a trigger holds for more
/// than 10 seconds, writes one line describing the slowdown to
/// ~/Library/Logs/MacMonitor/incidents.jsonl. Costs nothing while calm.
/// (A runaway process is ten minutes old before its trigger first shows.)
final class IncidentRecorder {
    /// Hot at three consecutive 5 s ticks means the condition held for over 10 s.
    private static let sustainTicks = 3
    private static let calmTicksToClose = 2
    /// Long slowdowns are logged in 5-minute chunks, so a quit or crash
    /// mid-incident loses little.
    private static let maxTicks = 60
    /// Ticks stop while the Mac sleeps. Trouble on either side of a gap this
    /// long is two slowdowns (or none), not one that lasted all night.
    private static let maxGap: TimeInterval = 60
    private static let maxLogBytes = 1_048_576
    private static let recentLimit = 20

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacMonitor/incidents.jsonl")

    /// Newest first, each slowdown whole however many chunks it was logged in.
    private(set) var recent: [Incident]

    private let url: URL
    private var hot: [HistoryEntry] = []
    private var calmTicks = 0
    /// Set while a run that was cut at `maxTicks` is still going, so that it
    /// stays "ongoing" across the cut and its tail is logged however short.
    private var continuing = false
    private var lastTick: Date?

    var isOngoing: Bool { continuing || hot.count >= Self.sustainTicks }

    /// - Parameter logURL: tests point this somewhere disposable.
    init(logURL: URL = IncidentRecorder.logURL) {
        url = logURL
        recent = Array(Incident.coalesced(Self.load(from: logURL)).suffix(Self.recentLimit).reversed())
    }

    func record(_ entry: HistoryEntry) {
        if let lastTick, entry.time.timeIntervalSince(lastTick) > Self.maxGap { close() }
        lastTick = entry.time

        if Trigger.active(in: entry).isEmpty {
            guard !hot.isEmpty || continuing else { return }
            calmTicks += 1
            if !isOngoing || calmTicks >= Self.calmTicksToClose { close() }
        } else {
            calmTicks = 0
            hot.append(entry)
            if hot.count >= Self.maxTicks {
                close()
                continuing = true
            }
        }
    }

    /// Ends the current run: logged if it went on long enough to count,
    /// forgotten as a blip otherwise.
    private func close() {
        defer {
            hot.removeAll()
            calmTicks = 0
            continuing = false
        }
        guard isOngoing, let first = hot.first, let last = hot.last else { return }
        let interval = SystemMonitor.refreshInterval
        let ticks = Double(hot.count)

        var triggers: Set<Trigger> = []
        var byName: [String: (cpu: Double, memory: UInt64, disk: Double)] = [:]
        var runaways: [String] = []
        var runawaySince = Date.distantFuture
        for entry in hot {
            triggers.formUnion(Trigger.active(in: entry))
            for runaway in entry.runaways {
                if !runaways.contains(runaway.name) { runaways.append(runaway.name) }
                runawaySince = min(runawaySince, runaway.since)
            }
            for c in entry.culprits {
                var sum = byName[c.name] ?? (0, 0, 0)
                sum.cpu += c.cpu
                sum.memory = max(sum.memory, c.memory)
                sum.disk += c.diskRate
                byName[c.name] = sum
            }
        }
        let tripped = Trigger.allCases.filter(triggers.contains)
        let culprits = Incident.ranked(
            byName.map { Culprit(name: $0.key, cpu: round1($0.value.cpu / ticks),
                                 memory: $0.value.memory, diskRate: ($0.value.disk / ticks).rounded()) },
            for: tripped)

        let worstPressure = hot.map(\.health.pressure).max() ?? .normal
        let worstThermal = hot.map(\.health.thermal).max { $0.rawValue < $1.rawValue } ?? .nominal
        // Each entry describes the interval that ended at its timestamp.
        var start = first.time.addingTimeInterval(-interval)
        // A runaway had been at it for a while before it counted as one, and
        // that is when this began. A later chunk starts where the last ended.
        if !continuing { start = min(start, runawaySince) }
        let incident = Incident(
            start: start,
            duration: last.time.timeIntervalSince(start).rounded(),
            triggers: tripped,
            peakCPU: round1(hot.map(\.cpu).max() ?? 0),
            peakPressure: worstPressure.label,
            peakThermal: worstThermal.label,
            swapUsed: hot.map(\.health.swapUsed).max() ?? 0,
            peakSwapRate: (hot.map { $0.health.swapInRate + $0.health.swapOutRate }.max() ?? 0).rounded(),
            peakDiskRate: (hot.map { $0.health.diskReadRate + $0.health.diskWriteRate }.max() ?? 0).rounded(),
            unattributedCPU: round1(hot.reduce(0) { $0 + $1.unattributedCPU } / ticks),
            culprits: culprits,
            runaways: runaways.isEmpty ? nil : runaways)

        // The file keeps the chunks; the list shows the slowdown whole.
        if let previous = recent.first, previous.isContinued(by: incident) {
            recent[0] = previous.merged(with: incident)
        } else {
            recent.insert(incident, at: 0)
            if recent.count > Self.recentLimit { recent.removeLast() }
        }
        Self.append(incident, to: url)
    }

    // MARK: - Log file

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static func append(_ incident: Incident, to logURL: URL) {
        guard var line = try? encoder.encode(incident) else { return }
        line.append(0x0A)
        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Over the cap: keep the newer half.
        if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > maxLogBytes,
           let data = try? Data(contentsOf: logURL) {
            let half = data.suffix(maxLogBytes / 2)
            let fromNextLine = half.firstIndex(of: 0x0A).map { half.suffix(from: $0 + 1) } ?? half
            try? Data(fromNextLine).write(to: logURL, options: .atomic)
        }

        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: logURL)
        }
    }

    /// Oldest first, one per line of the file, so a long slowdown comes back
    /// in chunks (`Incident.coalesced` joins them). Lines that don't parse
    /// (an older format) are skipped.
    static func load(from logURL: URL = logURL) -> [Incident] {
        guard let data = try? Data(contentsOf: logURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(Incident.self, from: $0) }
    }
}
