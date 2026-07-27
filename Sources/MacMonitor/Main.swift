import AppKit
import SwiftUI

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--sample") {
            runTextSample()
        } else {
            MacMonitorApp.main()
        }
    }

    /// One-shot terminal output for sanity-checking the numbers against `top`.
    private static func runTextSample() {
        let stats = SystemStats()
        let sampler = ProcessSampler()
        _ = stats.cpu()
        _ = sampler.sample()
        Thread.sleep(forTimeInterval: 2)

        let mem = stats.memory()
        let cpu = stats.cpu()
        print(String(format: "CPU: %.1f%% (user %.1f%%, sys %.1f%%)", cpu.total, cpu.user, cpu.system))
        print("Memory: \(SystemMonitor.gigabytes(mem.available)) available of \(SystemMonitor.gigabytes(mem.total)) " +
              "(app \(SystemMonitor.gigabytes(mem.appMemory)), wired \(SystemMonitor.gigabytes(mem.wired)), compressed \(SystemMonitor.gigabytes(mem.compressed)), free \(SystemMonitor.gigabytes(mem.free)))")

        let procs = sampler.sample().sorted { $0.cpu > $1.cpu }
        print("\n\(procs.count) processes; top 15 by CPU:")
        for p in procs.prefix(15) {
            print(String(format: "%6d  %-32s %6.1f%%  %@", p.pid,
                         (p.name as NSString).utf8String!, p.cpu,
                         SystemMonitor.compactBytes(p.memory)))
        }

        var groups: [(name: String, count: Int, cpu: Double, mem: UInt64)] = []
        for (key, members) in Dictionary(grouping: procs, by: \.responsiblePid) {
            let leader = members.first { $0.pid == key } ?? members[0]
            var cpu = 0.0
            var mem: UInt64 = 0
            for m in members {
                cpu += m.cpu
                mem += m.memory
            }
            groups.append((leader.name, members.count, cpu, mem))
        }
        groups.sort { $0.mem > $1.mem }
        print("\n\(groups.count) app groups; top 10 by memory:")
        for g in groups.prefix(10) {
            print(String(format: "%-36s ×%-3d %6.1f%%  %@",
                         (g.name as NSString).utf8String!, g.count, g.cpu,
                         SystemMonitor.compactBytes(g.mem)))
        }
    }
}

struct MacMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var monitor = SystemMonitor()

    var body: some Scene {
        MenuBarExtra {
            ContentView(monitor: monitor)
        } label: {
            // A single Text with inline symbols — MenuBarExtra labels don't
            // reliably render multiple sibling Image views.
            Text("\(Image(systemName: "cpu")) \(monitor.cpuPercentText)  \(Image(systemName: "memorychip")) \(monitor.ramPercentText)")
                .font(.system(size: 12, design: .monospaced))
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar-only: no Dock icon, no app switcher entry.
        NSApp.setActivationPolicy(.accessory)
    }
}
