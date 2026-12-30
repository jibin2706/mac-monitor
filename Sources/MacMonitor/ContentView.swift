import SwiftUI

enum SortKey: String, CaseIterable {
    case cpu = "CPU"
    case memory = "Memory"
}

enum Pane: String, CaseIterable {
    case now = "Now"
    case history = "Last 10 min"
    case slowdowns = "Slowdowns"
}

@MainActor
func kill(pids: [Int32], signal: Int32, thenRefresh monitor: SystemMonitor) {
    for pid in pids {
        _ = Darwin.kill(pid, signal)  // fails silently (EPERM) for other users' processes
    }
    // Give the process a moment to exit before resampling.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        monitor.refresh()
    }
}

struct ContentView: View {
    @ObservedObject var monitor: SystemMonitor
    @State private var pane: Pane
    @State private var sortBy: SortKey = .cpu
    @State private var filter = ""
    @State private var expanded: Set<GroupKey> = []
    @AppStorage("groupByApp") private var groupByApp = true

    init(monitor: SystemMonitor, pane: Pane = .now) {
        self.monitor = monitor
        _pane = State(initialValue: pane)
    }

    private var filteredProcesses: [ProcessSample] {
        guard !filter.isEmpty else { return monitor.processes }
        return monitor.processes.filter {
            $0.name.localizedCaseInsensitiveContains(filter) || $0.groupName.localizedCaseInsensitiveContains(filter)
        }
    }

    private func sortMembers(_ procs: [ProcessSample]) -> [ProcessSample] {
        switch sortBy {
        case .cpu: return procs.sorted { $0.cpu > $1.cpu }
        case .memory: return procs.sorted { $0.memory > $1.memory }
        }
    }

    private var groups: [ProcessGroup] {
        var result = ProcessGroup.grouping(filteredProcesses)
        switch sortBy {
        case .cpu: result.sort { $0.cpu > $1.cpu }
        case .memory: result.sort { $0.memory > $1.memory }
        }
        return result.prefix(60).map { group in
            var group = group
            group.members = sortMembers(group.members)
            return group
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(12)
            Divider()
            Picker("", selection: $pane) {
                ForEach(Pane.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            Group {
                switch pane {
                case .now:
                    VStack(spacing: 0) {
                        controls
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        Divider()
                        processList
                    }
                case .history:
                    HistoryView(entries: monitor.history.elements, capacity: monitor.history.capacity)
                case .slowdowns:
                    IncidentsView(incidents: monitor.incidents.recent)
                }
            }
            .frame(height: 360)
            Divider()
            footer
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .frame(width: 380)
        .onAppear { monitor.popoverVisible = true }
        .onDisappear { monitor.popoverVisible = false }
    }

    private var header: some View {
        VStack(spacing: 10) {
            gaugeRow(
                title: "CPU",
                symbol: "cpu",
                detail: String(format: "%.1f%% used  ·  %.1f%% user  ·  %.1f%% sys",
                               monitor.cpu.total, monitor.cpu.user, monitor.cpu.system),
                fraction: monitor.cpu.total / 100,
                tint: .blue)
            gaugeRow(
                title: "Memory",
                symbol: "memorychip",
                detail: String(format: "%@ used (%.0f%%)  ·  %@ available of %@",
                               SystemMonitor.gigabytes(monitor.memory.used),
                               monitor.memory.usedFraction * 100,
                               SystemMonitor.gigabytes(monitor.memory.available),
                               SystemMonitor.gigabytes(monitor.memory.total)),
                fraction: monitor.memory.usedFraction,
                tint: monitor.memory.usedFraction > 0.85 ? .orange : .green)
            HStack {
                Spacer()
                Text("app \(SystemMonitor.gigabytes(monitor.memory.appMemory))" +
                     " · wired \(SystemMonitor.gigabytes(monitor.memory.wired))" +
                     " · compressed \(SystemMonitor.gigabytes(monitor.memory.compressed))" +
                     " · free \(SystemMonitor.gigabytes(monitor.memory.free))")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, -6)
            healthGrid
        }
    }

    /// Pressure, swap, thermal and disk: quiet when fine, coloured when not.
    private var healthGrid: some View {
        let h = monitor.health
        let swapping = h.swapOutRate + h.swapInRate >= 1_048_576
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
            GridRow {
                healthItem("Pressure", h.pressure.label,
                           alert: h.pressure == .critical ? .red : h.pressure == .warning ? .orange : nil)
                healthItem("Swap", "\(SystemMonitor.gigabytes(h.swapUsed)) · in \(SystemMonitor.rate(h.swapInRate)) · out \(SystemMonitor.rate(h.swapOutRate))",
                           alert: swapping ? .orange : nil)
            }
            GridRow {
                healthItem("Thermal", h.thermal.label,
                           alert: h.thermal == .critical ? .red : h.thermal == .serious ? .orange : nil)
                healthItem("Disk", "R \(SystemMonitor.rate(h.diskReadRate)) · W \(SystemMonitor.rate(h.diskWriteRate))",
                           alert: nil)
            }
        }
    }

    private func healthItem(_ label: String, _ value: String, alert: Color?) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.tertiary)
            Text(value)
                .foregroundStyle(alert ?? .secondary)
                .fontWeight(alert == nil ? .regular : .semibold)
                .lineLimit(1)
        }
        .font(.system(size: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gaugeRow(title: String, symbol: String, detail: String, fraction: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 14)
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(.quaternary)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(tint)
                        .frame(width: max(0, min(1, fraction)) * geo.size.width)
                }
            }
            .frame(height: 6)
            .animation(.easeOut(duration: 0.3), value: fraction)
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Picker("", selection: $sortBy) {
                ForEach(SortKey.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 130)

            TextField("Filter", text: $filter)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))

            Toggle("Group", isOn: $groupByApp)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help("Group processes under the app responsible for them")
        }
    }

    private var processList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if groupByApp {
                    ForEach(groups) { group in
                        GroupRow(
                            group: group,
                            highlight: sortBy,
                            isExpanded: expanded.contains(group.key),
                            monitor: monitor,
                            toggle: {
                                if expanded.contains(group.key) {
                                    expanded.remove(group.key)
                                } else {
                                    expanded.insert(group.key)
                                }
                            })
                        if expanded.contains(group.key), group.members.count > 1 {
                            ForEach(group.members) { proc in
                                ProcessRow(proc: proc, highlight: sortBy, indented: true, monitor: monitor)
                            }
                        }
                        Divider().opacity(0.4)
                    }
                } else {
                    ForEach(sortMembers(filteredProcesses).prefix(60)) { proc in
                        ProcessRow(proc: proc, highlight: sortBy, indented: false, monitor: monitor)
                        Divider().opacity(0.4)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            if monitor.incidents.isOngoing {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                Text("Slowdown in progress, being logged")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else {
                Text("\(monitor.processes.count) processes · refreshes every 5s")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .font(.system(size: 11))
        }
    }
}

private struct GroupRow: View {
    let group: ProcessGroup
    let highlight: SortKey
    let isExpanded: Bool
    let monitor: SystemMonitor
    let toggle: () -> Void

    var body: some View {
        Button(action: { if group.members.count > 1 { toggle() } }) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .opacity(group.members.count > 1 ? 1 : 0)
                Image(nsImage: IconCache.shared.icon(forPath: group.path))
                Text(group.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if group.members.count > 1 {
                    Text("\(group.members.count)")
                        .font(.system(size: 9))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(String(format: "%.1f%%", group.cpu))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(highlight == .cpu ? .primary : .secondary)
                    .frame(width: 58, alignment: .trailing)
                Text(SystemMonitor.compactBytes(group.memory))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(highlight == .memory ? .primary : .secondary)
                    .frame(width: 76, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Quit \(group.name)") {
                // An app quits cleanly when its main process is asked to; a
                // shell command has no such leader, so ask every member.
                let pids = group.key.command == nil ? [group.key.responsiblePid] : group.members.map(\.pid)
                kill(pids: pids, signal: SIGTERM, thenRefresh: monitor)
            }
            Button("Force Kill All (\(group.members.count) processes)", role: .destructive) {
                kill(pids: group.members.map(\.pid), signal: SIGKILL, thenRefresh: monitor)
            }
        }
    }
}

private struct ProcessRow: View {
    let proc: ProcessSample
    let highlight: SortKey
    let indented: Bool
    let monitor: SystemMonitor

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: IconCache.shared.icon(forPath: proc.path))
                .opacity(indented ? 0.7 : 1)
            Text(proc.name)
                .font(.system(size: 11.5))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(indented ? .secondary : .primary)
                .help("\(proc.name) (pid \(proc.pid))")
            Text(String(proc.pid))
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            Text(String(format: "%.1f%%", proc.cpu))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
            Text(SystemMonitor.compactBytes(proc.memory))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 76, alignment: .trailing)
        }
        .padding(.leading, indented ? 26 : 0)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Quit (SIGTERM)") {
                kill(pids: [proc.pid], signal: SIGTERM, thenRefresh: monitor)
            }
            Button("Force Kill (SIGKILL)", role: .destructive) {
                kill(pids: [proc.pid], signal: SIGKILL, thenRefresh: monitor)
            }
        }
    }
}
