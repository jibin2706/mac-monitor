import Foundation

/// Fixed-capacity buffer that overwrites its oldest element once full.
struct RingBuffer<Element> {
    private var storage: [Element] = []
    private var next = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
        storage.reserveCapacity(capacity)
    }

    mutating func append(_ element: Element) {
        if storage.count < capacity {
            storage.append(element)
        } else {
            storage[next] = element
        }
        next = (next + 1) % capacity
    }

    var count: Int { storage.count }

    /// The newest element.
    var last: Element? {
        storage.isEmpty ? nil : storage[(next + capacity - 1) % capacity]
    }

    /// Oldest first.
    var elements: [Element] {
        storage.count < capacity ? storage : Array(storage[next...] + storage[..<next])
    }
}

/// One app's share of the load at a moment in time, detached from pids so
/// it stays meaningful after the processes are gone.
struct Culprit: Codable, Hashable {
    let name: String
    /// Percent of total machine CPU.
    let cpu: Double
    let memory: UInt64
    /// Bytes read plus written per second.
    let diskRate: Double

    /// The handful of apps worth remembering from a full sample: the top
    /// few by CPU, by memory and by disk I/O, heaviest CPU first.
    static func top(of groups: [ProcessGroup]) -> [Culprit] {
        var picked: [GroupKey: ProcessGroup] = [:]
        for g in groups.sorted(by: { $0.cpu > $1.cpu }).prefix(5) where g.cpu >= 1 {
            picked[g.key] = g
        }
        for g in groups.sorted(by: { $0.memory > $1.memory }).prefix(3) {
            picked[g.key] = g
        }
        for g in groups.sorted(by: { $0.diskRate > $1.diskRate }).prefix(3) where g.diskRate >= 1_048_576 {
            picked[g.key] = g
        }
        return picked.values
            .map { Culprit(name: $0.name, cpu: $0.cpu, memory: $0.memory, diskRate: $0.diskRate) }
            .sorted { ($0.cpu, $0.memory) > ($1.cpu, $1.memory) }
    }
}

/// Everything remembered about one refresh.
struct HistoryEntry {
    let time: Date
    let cpu: Double
    let memoryUsedFraction: Double
    let health: HealthStats
    /// From the most recent process sample, which may be one tick older
    /// than `time` while the machine is calm (see `SystemMonitor`).
    let culprits: [Culprit]
    /// Machine CPU that no readable process accounts for: the kernel and
    /// other users' processes (root daemons such as mds_stores or backupd).
    let unattributedCPU: Double
    /// As of the same process sample as `culprits`.
    var runaways: [Runaway] = []
}
