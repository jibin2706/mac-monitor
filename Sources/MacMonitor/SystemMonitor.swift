import Foundation
import SwiftUI

@MainActor
final class SystemMonitor: ObservableObject {
    @Published var memory = MemoryStats()
    @Published var cpu = CPUStats()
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

    func refresh() {
        memory = stats.memory()
        cpu = stats.cpu()
        processes = sampler.sample()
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

    nonisolated static func compactBytes(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 { return String(format: "%.2f GB", mb / 1024) }
        if mb >= 10 { return String(format: "%.0f MB", mb) }
        return String(format: "%.1f MB", mb)
    }
}
