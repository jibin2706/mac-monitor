import Foundation

/// A reason the machine counts as "slow right now".
enum Trigger: String, Codable, CaseIterable {
    case cpu = "CPU"
    case pressure = "Memory pressure"
    case swap = "Swap"
    case thermal = "Thermal"

    static let cpuPercent = 80.0
    static let swapBytesPerSecond = 2.0 * 1_048_576

    static func active(in entry: HistoryEntry) -> Set<Trigger> {
        var set: Set<Trigger> = []
        if entry.cpu >= cpuPercent { set.insert(.cpu) }
        if entry.health.pressure > .normal { set.insert(.pressure) }
        if entry.health.swapInRate + entry.health.swapOutRate >= swapBytesPerSecond { set.insert(.swap) }
        if entry.health.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue { set.insert(.thermal) }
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

    var id: Date { start }

    var headline: String {
        var parts: [String] = []
        for trigger in triggers {
            switch trigger {
            case .cpu: parts.append(String(format: "CPU %.0f%%", peakCPU))
            case .pressure: parts.append("memory pressure \(peakPressure.lowercased())")
            case .swap: parts.append("swapping \(SystemMonitor.rate(peakSwapRate))")
            case .thermal: parts.append("thermal \(peakThermal.lowercased())")
            }
        }
        return parts.joined(separator: " · ")
    }

    var durationText: String {
        duration < 90 ? String(format: "%.0f s", duration) : String(format: "%.0f min", duration / 60)
    }
}

/// Watches the stream of history entries and, when a trigger holds for more
/// than 10 seconds, writes one line describing the slowdown to
/// ~/Library/Logs/MacMonitor/incidents.jsonl. Costs nothing while calm.
final class IncidentRecorder {
    /// Hot at three consecutive 5 s ticks means the condition held for over 10 s.
    private static let sustainTicks = 3
    private static let calmTicksToClose = 2
    /// Long slowdowns are logged in 5-minute chunks, so a quit or crash
    /// mid-incident loses little.
    private static let maxTicks = 60
    private static let maxLogBytes = 1_048_576
    private static let recentLimit = 20

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacMonitor/incidents.jsonl")

    /// Newest first.
    private(set) var recent: [Incident]

    private var hot: [HistoryEntry] = []
    private var calmTicks = 0

    var isOngoing: Bool { hot.count >= Self.sustainTicks }

    init() {
        recent = Array(Self.load().suffix(Self.recentLimit).reversed())
    }

    func record(_ entry: HistoryEntry) {
        if Trigger.active(in: entry).isEmpty {
            guard !hot.isEmpty else { return }
            calmTicks += 1
            if !isOngoing {
                hot.removeAll()  // a blip, not a slowdown
                calmTicks = 0
            } else if calmTicks >= Self.calmTicksToClose {
                close()
            }
        } else {
            calmTicks = 0
            hot.append(entry)
            if hot.count >= Self.maxTicks { close() }
        }
    }

    private func close() {
        defer {
            hot.removeAll()
            calmTicks = 0
        }
        guard let first = hot.first, let last = hot.last else { return }
        let interval = SystemMonitor.refreshInterval
        let ticks = Double(hot.count)

        var triggers: Set<Trigger> = []
        var byName: [String: (cpu: Double, memory: UInt64, disk: Double)] = [:]
        for entry in hot {
            triggers.formUnion(Trigger.active(in: entry))
            for c in entry.culprits {
                var sum = byName[c.name] ?? (0, 0, 0)
                sum.cpu += c.cpu
                sum.memory = max(sum.memory, c.memory)
                sum.disk += c.diskRate
                byName[c.name] = sum
            }
        }
        // Rank by what the incident was about: memory for pressure/swap, CPU
        // otherwise, where big-but-idle apps are just noise and are dropped.
        let memoryIncident = triggers.isDisjoint(with: [.cpu, .thermal])
        let culprits = byName
            .map { Culprit(name: $0.key, cpu: Self.round1($0.value.cpu / ticks),
                           memory: $0.value.memory, diskRate: ($0.value.disk / ticks).rounded()) }
            .filter { memoryIncident || $0.cpu >= 1 }
            .sorted { memoryIncident ? $0.memory > $1.memory : $0.cpu > $1.cpu }
            .prefix(5)

        let worstPressure = hot.map(\.health.pressure).max() ?? .normal
        let worstThermal = hot.map(\.health.thermal).max { $0.rawValue < $1.rawValue } ?? .nominal
        let incident = Incident(
            // Each entry describes the interval that ended at its timestamp.
            start: first.time.addingTimeInterval(-interval),
            duration: (last.time.timeIntervalSince(first.time) + interval).rounded(),
            triggers: Trigger.allCases.filter(triggers.contains),
            peakCPU: Self.round1(hot.map(\.cpu).max() ?? 0),
            peakPressure: worstPressure.label,
            peakThermal: worstThermal.label,
            swapUsed: hot.map(\.health.swapUsed).max() ?? 0,
            peakSwapRate: (hot.map { $0.health.swapInRate + $0.health.swapOutRate }.max() ?? 0).rounded(),
            peakDiskRate: (hot.map { $0.health.diskReadRate + $0.health.diskWriteRate }.max() ?? 0).rounded(),
            unattributedCPU: Self.round1(hot.reduce(0) { $0 + $1.unattributedCPU } / ticks),
            culprits: Array(culprits))

        recent.insert(incident, at: 0)
        if recent.count > Self.recentLimit { recent.removeLast() }
        Self.append(incident)
    }

    private static func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    // MARK: - Log file

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static func append(_ incident: Incident) {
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

    /// Oldest first. Lines that don't parse (an older format) are skipped.
    static func load() -> [Incident] {
        guard let data = try? Data(contentsOf: logURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(Incident.self, from: $0) }
    }
}
