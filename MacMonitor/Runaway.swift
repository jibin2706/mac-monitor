import Foundation

/// A process that has kept about a whole core busy, without a break, for
/// long enough to look stuck rather than hard at work.
struct Runaway: Hashable {
    /// The group it belongs to, named as in the process list.
    let name: String
    let since: Date
}

/// Finds runaways in the stream of process samples.
///
/// CPU figures are shares of the whole machine, so a process spinning on one
/// core of eight reads 12%: nowhere near what turns a row red or counts as a
/// slowdown, however long it goes on. It drains the battery and spins up the
/// fans all the same, and is the one thing here that is judged per process.
struct RunawayDetector {
    /// Of one core, averaged over a sample.
    static let coreShare = 0.9
    /// Long enough to outlast a build, an install or a test run.
    static let sustain: TimeInterval = 600
    /// Samples further apart than this mean the Mac slept in between.
    private static let maxGap: TimeInterval = 60

    private var busySince: [Int32: Date] = [:]
    private var lastSample: Date?

    /// Call once per process sample, with the time it was taken. Returns
    /// the groups that hold a runaway right now, longest-running first.
    mutating func update(with samples: [ProcessSample], at now: Date,
                         cores: Int = ProcessInfo.processInfo.activeProcessorCount) -> [Runaway] {
        var previous = lastSample
        lastSample = now
        if let last = previous, now.timeIntervalSince(last) > Self.maxGap {
            busySince.removeAll()
            previous = nil
        }

        let threshold = Self.coreShare * 100 / Double(max(1, cores))
        var stillBusy: [Int32: Date] = [:]
        var found: [String: Date] = [:]
        for sample in samples where sample.cpu >= threshold {
            // A sample describes the stretch since the one before it.
            let since = busySince[sample.pid] ?? previous ?? now
            stillBusy[sample.pid] = since
            if now.timeIntervalSince(since) >= Self.sustain {
                found[sample.groupName] = min(found[sample.groupName] ?? since, since)
            }
        }
        busySince = stillBusy
        return found.map { Runaway(name: $0.key, since: $0.value) }
            .sorted { ($0.since, $0.name) < ($1.since, $1.name) }
    }
}
