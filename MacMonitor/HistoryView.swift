import AppKit
import SwiftUI

/// The last 10 minutes of CPU as a small chart you can scrub: hover a moment
/// to see the health signals and the heaviest apps at that time.
struct HistoryView: View {
    let entries: [HistoryEntry]
    let capacity: Int

    @State private var hoverIndex: Int?

    private var selectedIndex: Int? {
        guard !entries.isEmpty else { return nil }
        return min(hoverIndex ?? entries.count - 1, entries.count - 1)
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        if entries.count < 2 {
            EmptyState(symbol: "chart.xyaxis.line",
                       text: "Collecting history. The last 10 minutes will appear here, one point every \(Int(SystemMonitor.refreshInterval)) seconds.")
        } else {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    chart.frame(height: 72)
                    HStack {
                        Text("10 min ago")
                        Spacer()
                        Text(hoverIndex == nil ? "CPU, % of all cores · hover to inspect" : "CPU, % of all cores")
                        Spacer()
                        Text("now")
                    }
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    if let i = selectedIndex { readout(entries[i]) }
                }
                .padding(12)
                Divider()
                if let i = selectedIndex { culprits(entries[i]) }
            }
        }
    }

    // MARK: - Chart

    /// Newest point sits at the right edge; a short history leaves the left empty.
    private func x(_ index: Int, width: CGFloat) -> CGFloat {
        let slotsFromNow = CGFloat(entries.count - 1 - index)
        return width - slotsFromNow / CGFloat(capacity - 1) * width
    }

    private var chart: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let slot = w / CGFloat(capacity - 1)
            let y = { (cpu: Double) in h - CGFloat(max(0, min(100, cpu))) / 100 * h }
            let line = Path { path in
                for (i, entry) in entries.enumerated() {
                    let point = CGPoint(x: x(i, width: w), y: y(entry.cpu))
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
            let area = Path { path in
                path.addPath(line)
                path.addLine(to: CGPoint(x: w, y: h))
                path.addLine(to: CGPoint(x: x(0, width: w), y: h))
                path.closeSubpath()
            }

            ZStack(alignment: .topLeading) {
                // Moments that counted as slow, as bands behind the line.
                Path { path in
                    for (i, entry) in entries.enumerated() where !Trigger.active(in: entry).isEmpty {
                        path.addRect(CGRect(x: x(i, width: w) - slot, y: 0, width: slot, height: h))
                    }
                }
                .fill(Color.orange.opacity(0.22))

                // Recessive grid: 50% and the 0/100% frame.
                Path { path in
                    for fraction in [0.0, 0.5, 1.0] {
                        path.move(to: CGPoint(x: 0, y: h * fraction))
                        path.addLine(to: CGPoint(x: w, y: h * fraction))
                    }
                }
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)

                area.fill(LinearGradient(colors: [Color.blue.opacity(0.38), Color.blue.opacity(0.04)],
                                         startPoint: .top, endPoint: .bottom))
                line.stroke(Color.blue, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))

                if let i = selectedIndex {
                    let px = x(i, width: w)
                    Path { path in
                        path.move(to: CGPoint(x: px, y: 0))
                        path.addLine(to: CGPoint(x: px, y: h))
                    }
                    .stroke(Color.primary.opacity(0.35), lineWidth: 1)
                    Circle()
                        .fill(Color.blue)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                        .frame(width: 8, height: 8)
                        .position(x: px, y: y(entries[i].cpu))
                }

                Text("100%")
                    .font(.system(size: 8))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 2)
                    .padding(.top, 1)
            }
            .clipped()
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let slotsFromNow = Int(((w - location.x) / slot).rounded())
                    hoverIndex = max(0, min(entries.count - 1, entries.count - 1 - slotsFromNow))
                case .ended:
                    hoverIndex = nil
                }
            }
        }
    }

    // MARK: - Selected moment

    private func readout(_ entry: HistoryEntry) -> some View {
        let h = entry.health
        let triggers = Trigger.allCases.filter(Trigger.active(in: entry).contains)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(Self.clock.string(from: entry.time))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                Text(String(format: "CPU %.0f%%  ·  Memory %.0f%%", entry.cpu, entry.memoryUsedFraction * 100))
                    .font(.system(size: 11))
                Spacer()
                if !triggers.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        // A runaway keeps a core busy; it doesn't make the machine slow.
                        Text((triggers == [.runaway] ? "" : "Slow: ") + triggers.map(\.rawValue).joined(separator: ", "))
                    }
                    .font(.system(size: 10, weight: .medium))
                    .help(entry.runaways.isEmpty ? "" : "Kept a core busy for over "
                          + "\(Int(RunawayDetector.sustain / 60)) minutes: " + entry.runaways.map(\.name).joined(separator: ", "))
                }
            }
            Text("Pressure \(h.pressure.label)  ·  Swap \(SystemMonitor.rate(h.swapInRate + h.swapOutRate))" +
                 "  ·  Thermal \(h.thermal.label)  ·  Disk \(SystemMonitor.rate(h.diskReadRate + h.diskWriteRate))")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func culprits(_ entry: HistoryEntry) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                culpritRow(hoverIndex == nil ? "Heaviest apps now" : "Heaviest apps at \(Self.clock.string(from: entry.time))",
                           "CPU", "Memory", "Disk", header: true)
                ForEach(entry.culprits, id: \.self) { c in
                    culpritRow(c.name,
                               String(format: "%.1f%%", c.cpu),
                               SystemMonitor.compactBytes(c.memory),
                               c.diskRate >= 102_400 ? SystemMonitor.rate(c.diskRate) : "")
                    Divider().opacity(0.4)
                }
                if entry.unattributedCPU >= SystemMonitor.unattributedWorthShowing {
                    culpritRow("Kernel and root daemons", String(format: "%.1f%%", entry.unattributedCPU), "", "")
                        .help("CPU that no process listed here accounts for: the kernel, and other users' processes (such as mds_stores or backupd) that haven't been measured yet.")
                }
            }
        }
    }

    private func culpritRow(_ name: String, _ cpu: String, _ memory: String, _ disk: String,
                            header: Bool = false) -> some View {
        HStack(spacing: 6) {
            Text(name)
                .font(.system(size: header ? 9.5 : 11.5))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(cpu).frame(width: 48, alignment: .trailing)
            Text(memory).frame(width: 62, alignment: .trailing)
            Text(disk).frame(width: 76, alignment: .trailing)
        }
        .lineLimit(1)
        .font(header ? .system(size: 9.5) : .system(size: 11).monospacedDigit())
        .foregroundStyle(header ? .tertiary : .secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

/// The slowdowns the recorder has logged, newest first.
struct IncidentsView: View {
    let incidents: [Incident]

    private static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true  // "Today", "Yesterday"
        return f
    }()

    var body: some View {
        if incidents.isEmpty {
            EmptyState(symbol: "checkmark.circle",
                       text: "No slowdowns logged yet. One is recorded whenever CPU, memory pressure, swapping or thermal state stays bad for more than 10 seconds, or one process keeps a core busy for \(Int(RunawayDetector.sustain / 60)) minutes, even with this window closed.")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(incidents) { incident in
                        row(incident)
                        Divider().opacity(0.4)
                    }
                    Button("Show log in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([IncidentRecorder.logURL])
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10))
                    .padding(12)
                }
            }
        }
    }

    private func row(_ incident: Incident) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(Self.when.string(from: incident.start))
                    .font(.system(size: 11, weight: .semibold))
                Text("for \(incident.durationText)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(incident.headline.prefix(1).uppercased() + incident.headline.dropFirst())
                .font(.system(size: 11))
            Text(who(incident))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// "node (via Terminal) 61% · Google Chrome 2.66 GB": CPU share where
    /// that is the story, memory where it isn't.
    private func who(_ incident: Incident) -> String {
        var parts = incident.culprits.map { c in
            c.cpu >= 1 ? String(format: "%@ %.0f%%", c.name, c.cpu)
                       : "\(c.name) \(SystemMonitor.compactBytes(c.memory))"
        }
        if incident.unattributedCPU >= SystemMonitor.unattributedWorthShowing {
            parts.append(String(format: "kernel and root daemons %.0f%%", incident.unattributedCPU))
        }
        return parts.isEmpty ? "No single app stood out" : parts.joined(separator: "  ·  ")
    }
}
