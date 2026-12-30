import Foundation
import SwiftUI

@MainActor
final class SystemMonitor: ObservableObject {
    @Published var memory = MemoryStats()
    @Published var cpu = CPUStats()
    @Published var health = HealthStats()
    @Published var processes: [ProcessSample] = []

    private let stats = SystemStats()
    private let sampler = ProcessSampler()
    private var timer: Timer?

    init() {
        refresh()
        // Prime the tick counters so the second sample (2s in) shows real deltas.
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// True while the popover is open. Per-process sampling is by far the
    /// most expensive part of a refresh, so it only runs while visible.
    var popoverVisible = false {
        didSet {
            guard popoverVisible, !oldValue else { return }
            refresh()
            // The first sample has no baseline for per-process CPU deltas;
            // take a quick follow-up so real numbers appear within a second.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.popoverVisible else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        memory = stats.memory()
        cpu = stats.cpu()
        health = stats.health()
        if popoverVisible {
            processes = sampler.sample()
        }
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
