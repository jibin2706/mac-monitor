import Foundation
import SwiftUI

/// How the menu bar item presents itself; chosen in the popover's settings menu.
enum MenuBarStyle: String, CaseIterable {
    case gauge, icons, letters

    static let defaultsKey = "menuBarStyle"

    static var current: MenuBarStyle {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(MenuBarStyle.init) ?? .gauge
    }

    var title: String {
        switch self {
        case .gauge: "Gauge (numbers only when busy)"
        case .icons: "Icons and numbers"
        case .letters: "Letters and numbers (C24 M71)"
        }
    }
}

/// The two numbers in the menu bar. Its own object so that the label only
/// redraws when the text actually changes.
@MainActor
final class MenuBarLabel: ObservableObject {
    @Published private(set) var cpu = ""
    @Published private(set) var ram = ""
    /// While the machine is calm the label is just this gauge symbol; nil
    /// means something is elevated and the numbers should show.
    @Published private(set) var calmSymbol: String?
    @Published private(set) var style = MenuBarStyle.current

    func update(cpu: String, ram: String, calmSymbol: String?, style: MenuBarStyle) {
        if style != self.style { self.style = style }
        if calmSymbol != self.calmSymbol { self.calmSymbol = calmSymbol }
        // The numbers aren't drawn while calm, so don't redraw for them.
        guard calmSymbol == nil else { return }
        if cpu != self.cpu { self.cpu = cpu }
        if ram != self.ram { self.ram = ram }
    }
}

@MainActor
final class SystemMonitor: ObservableObject {
    // Deliberately not @Published. MenuBarExtra keeps the popover's view
    // tree alive after it closes, so publishing every refresh made SwiftUI
    // re-evaluate and re-lay-out the hidden popover every 5 s, which cost
    // more CPU than all the sampling combined. `refresh()` announces
    // changes by hand, and only while the popover is on screen.
    private(set) var memory = MemoryStats()
    private(set) var cpu = CPUStats()
    private(set) var health = HealthStats()
    private(set) var processes: [ProcessSample] = []

    let label = MenuBarLabel()

    nonisolated static let refreshInterval: TimeInterval = 5

    /// The last 10 minutes, one entry per timer tick. Deliberately not
    /// @Published: it changes on every tick anyway, alongside `cpu`.
    private(set) var history = RingBuffer<HistoryEntry>(capacity: Int(600 / refreshInterval))

    /// Turns sustained trouble in the history into logged incidents.
    let incidents = IncidentRecorder()

    private let stats = SystemStats()
    private let sampler = ProcessSampler()
    private let otherUsers = OtherUsersSampler()
    /// Percent of machine CPU that no readable process accounts for, from
    /// which the history and the slowdown log give it a line.
    nonisolated static let unattributedWorthShowing = 5.0
    /// And from which it is worth a `ps` to find out whose it is. Around
    /// twice what the kernel and a thousand idle daemons come to, so that
    /// a calm machine is never asked.
    nonisolated static let unattributedWorthNaming = 10.0
    private var timer: Timer?
    private var tick = 0

    // Kept from the most recent process sample, whether or not it was published.
    private var lastSamples: [ProcessSample] = []
    private var lastSampleTime = Date.distantPast
    private var lastCulprits: [Culprit] = []
    private var lastUnattributedCPU = 0.0
    private var runawayDetector = RunawayDetector()
    /// Processes that have kept a core busy for ten minutes and still are,
    /// as of the most recent process sample.
    private(set) var runaways: [Runaway] = []
    /// Machine CPU readings since the last process sample, so the two can
    /// be compared over the same stretch of time.
    private var cpuSinceSample: [Double] = []

    init() {
        refresh()  // primes the delta baselines; the first real numbers come a tick later
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.timerFired() }
        }
        // Lets the system fire this together with other timers rather than
        // wake the CPU for it alone. Every rate is worked out from the time
        // that actually passed, so a late tick doesn't skew anything.
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// True while the popover is open, which is the only time the full
    /// process list is published to the UI.
    var popoverVisible = false {
        didSet {
            guard popoverVisible, !oldValue else { return }
            // The background sample may be up to two ticks old; take a fresh
            // one unless that would leave too short an interval for honest rates.
            if Date().timeIntervalSince(lastSampleTime) >= 1 {
                refresh()
            } else {
                objectWillChange.send()
                processes = lastSamples
            }
        }
    }

    /// Something looks off, so it's worth paying for process detail every tick.
    private var isElevated: Bool {
        cpu.total >= 50
            || health.pressure > .normal
            || health.swapInRate + health.swapOutRate >= 1_048_576
            || health.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    private func timerFired() {
        tick += 1
        refresh(sampleProcesses: nil)
        let entry = HistoryEntry(
            time: Date(),
            cpu: cpu.total,
            memoryUsedFraction: memory.usedFraction,
            health: health,
            culprits: lastCulprits,
            unattributedCPU: lastUnattributedCPU,
            runaways: runaways)
        history.append(entry)
        incidents.record(entry)
    }

    /// - Parameter sampleProcesses: nil lets the monitor decide. Walking
    ///   every process costs ~10 ms, by far the most expensive part of a
    ///   refresh, so with the popover closed and the machine calm it runs
    ///   on alternate ticks only.
    func refresh(sampleProcesses: Bool? = true) {
        if popoverVisible { objectWillChange.send() }
        defer { updateLabel() }
        memory = stats.memory()
        cpu = stats.cpu()
        health = stats.health()
        cpuSinceSample.append(cpu.total)

        if sampleProcesses ?? (popoverVisible || isElevated || tick % 2 == 0) {
            lastSamples = sampler.sample()
            lastSampleTime = Date()
            let machineCPU = cpuSinceSample.reduce(0, +) / Double(cpuSinceSample.count)
            cpuSinceSample.removeAll(keepingCapacity: true)
            var unattributed = machineCPU - lastSamples.reduce(0) { $0 + $1.cpu }
            if unattributed >= Self.unattributedWorthNaming {
                unattributed -= otherUsers.fill(&lastSamples)
            }
            lastUnattributedCPU = max(0, unattributed)
            lastCulprits = Culprit.top(of: ProcessGroup.grouping(lastSamples))
            runaways = runawayDetector.update(with: lastSamples, at: lastSampleTime)
        }
        if popoverVisible {
            processes = lastSamples
        }
    }

    /// Redraws the menu bar item; also called when its style setting changes.
    func updateLabel() {
        // A change to a status item costs some 30 ms of CPU inside AppKit
        // and SwiftUI, several times what the sampling does, so it isn't
        // worth making for a menu bar nobody can see. The label catches up
        // on the first tick after the screen is back.
        guard !Self.menuBarHidden else { return }
        label.update(cpu: cpuPercentText, ram: ramPercentText, calmSymbol: calmSymbol, style: .current)
    }

    /// True while the screen is locked or the display is asleep.
    private static var menuBarHidden: Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        // The window server only lists this key while the screen is locked.
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool == true
    }

    /// The gauge to show in the menu bar instead of numbers, or nil when a
    /// reading deserves attention: busy CPU, memory pressure, swapping, heat
    /// or a runaway process.
    private var calmSymbol: String? {
        guard MenuBarStyle.current == .gauge else { return nil }
        let needsNumbers = cpu.total >= 70
            || health.pressure > .normal
            || health.swapInRate + health.swapOutRate >= 1_048_576
            || health.thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            || !runaways.isEmpty
        if needsNumbers { return nil }
        let needle = cpu.total < 15 ? 0 : cpu.total < 40 ? 33 : 50
        return "gauge.with.dots.needle.\(needle)percent"
    }

    var cpuPercentText: String {
        String(format: "%.0f%%", cpu.total)
    }

    var ramPercentText: String {
        String(format: "%.0f%%", memory.usedFraction * 100)
    }

    nonisolated static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1fG", Double(bytes) / 1_073_741_824)
    }

    nonisolated static func rate(_ bytesPerSecond: Double) -> String {
        let kb = bytesPerSecond / 1024
        if kb < 1 { return "0" }
        if kb < 1024 { return String(format: "%.0f KB/s", kb) }
        return String(format: "%.1f MB/s", kb / 1024)
    }

    nonisolated static func compactBytes(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 { return String(format: "%.2f GB", mb / 1024) }
        if mb >= 10 { return String(format: "%.0f MB", mb) }
        return String(format: "%.1f MB", mb)
    }
}
