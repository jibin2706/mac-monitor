import AppKit
import SwiftUI

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--sample") {
            runTextSample()
        } else if args.contains("--incidents") {
            printIncidents()
        } else if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            MainActor.assumeIsolated { runSnapshot(to: args[i + 1]) }
        } else {
            MacMonitorApp.main()
        }
    }

    /// Left-aligned in a column of the given width. `%-32s` can't do this:
    /// it reads the bytes as Mac Roman, so "Café" prints as "Caf√©".
    private static func column(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(0, width - text.count))
    }

    /// The slowdown log in plain English, oldest first.
    private static func printIncidents() {
        let incidents = Incident.coalesced(IncidentRecorder.load())
        guard !incidents.isEmpty else {
            print("No slowdowns logged yet (\(IncidentRecorder.logURL.path)).")
            return
        }
        let when = DateFormatter()
        when.dateFormat = "EEE d MMM HH:mm:ss"
        for incident in incidents {
            print("\(when.string(from: incident.start))  \(incident.durationText)  \(incident.headline)")
            for c in incident.culprits {
                print(String(format: "    %@ %5.1f%% CPU  %@%@", column(c.name, 44), c.cpu,
                             SystemMonitor.compactBytes(c.memory),
                             c.diskRate >= 1_048_576 ? "  disk \(SystemMonitor.rate(c.diskRate))" : ""))
            }
            if incident.unattributedCPU >= SystemMonitor.unattributedWorthShowing {
                print(String(format: "    %@ %5.1f%% CPU",
                             column("(kernel and root daemons)", 44), incident.unattributedCPU))
            }
        }
    }

    /// Renders the popover offscreen to a PNG: a way to look at the UI (or
    /// refresh the README screenshot) without Screen Recording permission.
    @MainActor
    private static func runSnapshot(to path: String) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let monitor = SystemMonitor()
        let args = CommandLine.arguments
        func option(_ name: String) -> String? {
            args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        // The system's appearance unless told otherwise, so that redoing a
        // screenshot doesn't depend on the time of day it is done at.
        switch option("--appearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        let pane = Pane.allCases.first { "\($0)" == option("--pane") } ?? .now
        // Default is long enough for one timer tick, so rates have a baseline.
        let wait = option("--wait").flatMap(Double.init) ?? 6
        let host = NSHostingView(rootView: ContentView(monitor: monitor, pane: pane)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(wait))

        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds),
              case _ = host.cacheDisplay(in: host.bounds, to: rep),
              let png = rep.representation(using: .png, properties: [:]),
              (try? png.write(to: URL(fileURLWithPath: path))) != nil
        else {
            FileHandle.standardError.write(Data("snapshot failed\n".utf8))
            exit(1)
        }
    }

    /// One-shot terminal output for sanity-checking the numbers against `top`.
    private static func runTextSample() {
        let stats = SystemStats()
        let sampler = ProcessSampler()
        let otherUsers = OtherUsersSampler()
        _ = stats.cpu()
        _ = stats.health()
        var baseline = sampler.sample()
        _ = otherUsers.fill(&baseline)
        Thread.sleep(forTimeInterval: 2)

        let mem = stats.memory()
        let cpu = stats.cpu()
        print(String(format: "CPU: %.1f%% (user %.1f%%, sys %.1f%%)", cpu.total, cpu.user, cpu.system))
        print("Memory: \(SystemMonitor.gigabytes(mem.available)) available of \(SystemMonitor.gigabytes(mem.total)) " +
              "(app \(SystemMonitor.gigabytes(mem.appMemory)), wired \(SystemMonitor.gigabytes(mem.wired)), compressed \(SystemMonitor.gigabytes(mem.compressed)), free \(SystemMonitor.gigabytes(mem.free)))")

        let health = stats.health()
        print("Pressure: \(health.pressure.label) · swap \(SystemMonitor.gigabytes(health.swapUsed)) used " +
              "(in \(SystemMonitor.rate(health.swapInRate)), out \(SystemMonitor.rate(health.swapOutRate)))")
        print("Thermal: \(health.thermal.label) · disk read \(SystemMonitor.rate(health.diskReadRate)), " +
              "write \(SystemMonitor.rate(health.diskWriteRate))")

        let started = DispatchTime.now().uptimeNanoseconds
        var procs = sampler.sample()
        let sampled = DispatchTime.now().uptimeNanoseconds
        let own = procs.reduce(0) { $0 + $1.cpu }
        // The monitor only asks ps while the load it can't name is high; here it always does.
        let others = otherUsers.fill(&procs)
        let asked = DispatchTime.now().uptimeNanoseconds
        procs.sort { $0.cpu > $1.cpu }
        print(String(format: "\n%d processes (sampled in %.1f ms, other users' through ps in %.1f ms); top 15 by CPU:",
                     procs.count, Double(sampled - started) / 1e6, Double(asked - sampled) / 1e6))
        print(String(format: "  yours %.1f%%, other users' %.1f%%, kernel and unmeasured %.1f%%",
                     own, others, max(0, cpu.total - own - others)))
        for p in procs.prefix(15) {
            print(String(format: "%6d  %@ %6.1f%%  %@", p.pid,
                         column(p.name, 32), p.cpu,
                         SystemMonitor.compactBytes(p.memory)))
        }

        let groups = ProcessGroup.grouping(procs).sorted { $0.memory > $1.memory }
        print("\n\(groups.count) app groups; top 10 by memory:")
        for g in groups.prefix(10) {
            print(String(format: "%@ ×%-3d %6.1f%%  %@",
                         column(g.name, 44), g.members.count, g.cpu,
                         SystemMonitor.compactBytes(g.memory)))
        }

        print("\nWhat the history buffer would keep from this sample:")
        for c in Culprit.top(of: groups) {
            print(String(format: "%@ %6.1f%%  %@  disk %@",
                         column(c.name, 44), c.cpu,
                         SystemMonitor.compactBytes(c.memory), SystemMonitor.rate(c.diskRate)))
        }
    }
}

struct MacMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var monitor = SystemMonitor()

    @MainActor
    private static var labelCache: (key: String, image: NSImage)?

    @MainActor
    static func labelImage(cpu: String, ram: String, calmSymbol: String?, letters: Bool) -> NSImage {
        let key = calmSymbol ?? "\(cpu)|\(ram)|\(letters)"
        if let cached = labelCache, cached.key == key { return cached.image }

        // Readings shorter than "99%" are padded to that width, so the item
        // doesn't resize (and shove its neighbours along) each time CPU
        // crosses 10%. The font is monospaced: a space is as wide as a digit.
        func padded(_ text: String) -> String {
            String(repeating: " ", count: max(0, 3 - text.count)) + text
        }
        let content = HStack(spacing: 8) {
            if let calmSymbol {
                // Nothing worth a number: one small gauge, needle following CPU.
                Image(systemName: calmSymbol).font(.system(size: 14))
            } else if letters {
                // "C24 M71": no icons and no percent signs.
                Text("C" + padded(cpu).dropLast())
                Text("M" + padded(ram).dropLast())
            } else {
                HStack(spacing: 3) {
                    Image(systemName: "cpu")
                    Text(padded(cpu))
                }
                HStack(spacing: 3) {
                    Image(systemName: "memorychip")
                    Text(padded(ram))
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .foregroundStyle(.black)  // template images only use the alpha channel

        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true  // recolors for light/dark menu bar
        labelCache = (key, image)
        return image
    }

    var body: some Scene {
        MenuBarExtra {
            ContentView(monitor: monitor)
        } label: {
            MenuBarLabelView(label: monitor.label)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var label: MenuBarLabel

    var body: some View {
        // MenuBarExtra labels won't draw SF Symbols mixed into Text, so
        // pre-render the whole label to a template image.
        Image(nsImage: MacMonitorApp.labelImage(cpu: label.cpu, ram: label.ram, calmSymbol: label.calmSymbol,
                                                letters: label.style == .letters))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sigusr1Source: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar-only: no Dock icon, no app switcher entry.
        NSApp.setActivationPolicy(.accessory)

        // Debug hook: `kill -USR1 <pid>` toggles the popover, e.g. for
        // taking screenshots without accessibility permissions.
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { Self.togglePopover() }
        source.resume()
        sigusr1Source = source
    }

    /// MenuBarExtra has no public "open" API; click our own status item.
    private static func togglePopover() {
        for window in NSApp.windows where window.className.contains("NSStatusBarWindow") {
            if let button = findStatusButton(in: window.contentView) {
                button.performClick(nil)
                return
            }
        }
    }

    private static func findStatusButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for sub in view.subviews {
            if let button = findStatusButton(in: sub) { return button }
        }
        return nil
    }
}
