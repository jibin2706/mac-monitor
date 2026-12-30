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
    @FocusState private var filterFocused: Bool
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
                        columnHeader
                        Divider().opacity(0.4)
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
        .background(shortcuts)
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
                tint: monitor.cpu.total >= 90 ? .red : monitor.cpu.total >= 70 ? .orange : .blue)
            gaugeRow(
                title: "Memory",
                symbol: "memorychip",
                detail: String(format: "%@ used (%.0f%%)  ·  %@ available of %@",
                               SystemMonitor.gigabytes(monitor.memory.used),
                               monitor.memory.usedFraction * 100,
                               SystemMonitor.gigabytes(monitor.memory.available),
                               SystemMonitor.gigabytes(monitor.memory.total)),
                fraction: monitor.memory.usedFraction,
                tint: memoryTint,
                segments: memorySegments.map { ($0.fraction, $0.opacity) })
            HStack(spacing: 10) {
                ForEach(memorySegments, id: \.label) { segment in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(memoryTint.opacity(segment.opacity))
                            .frame(width: 7, height: 7)
                        Text("\(segment.label) \(SystemMonitor.gigabytes(segment.bytes))")
                    }
                }
                Spacer()
                Text("Free \(SystemMonitor.gigabytes(monitor.memory.free))")
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .padding(.top, -5)
            healthGrid
        }
    }

    private var memoryTint: Color {
        monitor.memory.usedFraction > 0.85 ? .orange : .green
    }

    /// What "used" is made of, drawn as shades of one colour in the bar
    /// and named in the legend under it.
    private var memorySegments: [(label: String, bytes: UInt64, fraction: Double, opacity: Double)] {
        let m = monitor.memory
        let total = Double(max(m.total, 1))
        return [("App", m.appMemory, 1.0), ("Wired", m.wired, 0.62), ("Compressed", m.compressed, 0.34)]
            .map { ($0.0, $0.1, Double($0.1) / total, $0.2) }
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

    /// - Parameter segments: optional breakdown of the filled part, as
    ///   (fraction of the whole bar, opacity) pairs drawn left to right.
    private func gaugeRow(title: String, symbol: String, detail: String, fraction: Double, tint: Color,
                          segments: [(fraction: Double, opacity: Double)]? = nil) -> some View {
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
                    Rectangle().fill(.quaternary)
                    if let segments {
                        HStack(spacing: 0) {
                            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                                Rectangle()
                                    .fill(tint.opacity(segment.opacity))
                                    .frame(width: max(0, min(1, segment.fraction)) * geo.size.width)
                            }
                        }
                    } else {
                        Rectangle()
                            .fill(tint)
                            .frame(width: max(0, min(1, fraction)) * geo.size.width)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            .frame(height: 6)
            .animation(.easeOut(duration: 0.3), value: fraction)
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                TextField("Filter processes", text: $filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .focused($filterFocused)
                    .onExitCommand {
                        filter = ""
                        filterFocused = false
                    }
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear filter")
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.6)))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.accentColor.opacity(filterFocused ? 0.7 : 0), lineWidth: 1.5))
            .onTapGesture { filterFocused = true }

            Toggle("Group", isOn: $groupByApp)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .help("Group processes under the app responsible for them")
        }
    }

    /// Column titles that double as the sort control.
    private var columnHeader: some View {
        HStack(spacing: 6) {
            Text(groupByApp ? "App" : "Process")
            Spacer(minLength: 4)
            sortHeader(.cpu).frame(width: 58, alignment: .trailing)
            sortHeader(.memory).frame(width: 76, alignment: .trailing)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private func sortHeader(_ key: SortKey) -> some View {
        Button { sortBy = key } label: {
            HStack(spacing: 2) {
                if sortBy == key {
                    Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
                }
                Text(key.rawValue)
            }
            .foregroundStyle(sortBy == key ? .primary : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Sort by \(key.rawValue)")
    }

    /// ⌘F, ⌘1–3: invisible buttons that only exist to carry the shortcuts.
    private var shortcuts: some View {
        ZStack {
            Button("") {
                pane = .now
                filterFocused = true
            }
            .keyboardShortcut("f")
            ForEach(Array(Pane.allCases.enumerated()), id: \.offset) { index, target in
                Button("") { pane = target }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var processList: some View {
        if filteredProcesses.isEmpty {
            EmptyState(symbol: filter.isEmpty ? "hourglass" : "magnifyingglass",
                       text: filter.isEmpty ? "Reading processes…" : "No process matches “\(filter)”.")
        } else {
            processRows
        }
    }

    private var processRows: some View {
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
                Button { pane = .history } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Slowdown in progress, being logged")
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.tertiary)
                    }
                    .font(.system(size: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show what is using the machine right now")
            } else {
                Text("\(monitor.processes.count) processes · refreshes every \(Int(SystemMonitor.refreshInterval))s")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .font(.system(size: 11))
                .keyboardShortcut("q")
                .help("Quit MacMonitor (⌘Q)")
        }
    }
}

/// Centred icon and sentence for a pane with nothing to show.
struct EmptyState: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// CPU and memory figures, shared by both kinds of row.
private struct UsageColumns: View {
    let cpu: Double
    let memory: UInt64
    let highlight: SortKey?

    var body: some View {
        Text(String(format: "%.1f%%", cpu))
            .foregroundStyle(cpu >= 50 ? AnyShapeStyle(.red) : cpu >= 25 ? AnyShapeStyle(.orange)
                             : highlight == .cpu ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .frame(width: 58, alignment: .trailing)
        Text(SystemMonitor.compactBytes(memory))
            .foregroundStyle(highlight == .memory ? .primary : .secondary)
            .frame(width: 76, alignment: .trailing)
    }
}

/// The "…" that appears on a hovered row: the same actions as the
/// right-click menu, for people who would never think to right-click.
private struct RowActions<Items: View>: View {
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 16, height: 14)
        .help("Quit or force kill")
    }
}

private let rowHoverFill = Color.primary.opacity(0.07)

private struct GroupRow: View {
    let group: ProcessGroup
    let highlight: SortKey
    let isExpanded: Bool
    let monitor: SystemMonitor
    let toggle: () -> Void

    @State private var hovering = false

    private var expandable: Bool { group.members.count > 1 }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .opacity(expandable ? 1 : 0)
            Image(nsImage: IconCache.shared.icon(forPath: group.path))
            Text(group.name)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if expandable {
                Text("\(group.members.count)")
                    .font(.system(size: 9))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(.quaternary))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if hovering { RowActions { actions } }
            UsageColumns(cpu: group.cpu, memory: group.memory, highlight: highlight)
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(hovering ? rowHoverFill : .clear)
        .contentShape(Rectangle())
        .onTapGesture { if expandable { toggle() } }
        .onHover { hovering = $0 }
        .contextMenu { actions }
        .accessibilityAddTraits(expandable ? .isButton : [])
    }

    @ViewBuilder
    private var actions: some View {
        Button("Quit \(group.name)") {
            // An app quits cleanly when its main process is asked to; a
            // shell command has no such leader, so ask every member.
            let pids = group.key.command == nil ? [group.key.responsiblePid] : group.members.map(\.pid)
            kill(pids: pids, signal: SIGTERM, thenRefresh: monitor)
        }
        Button(expandable ? "Force Kill All (\(group.members.count) processes)" : "Force Kill", role: .destructive) {
            kill(pids: group.members.map(\.pid), signal: SIGKILL, thenRefresh: monitor)
        }
    }
}

private struct ProcessRow: View {
    let proc: ProcessSample
    let highlight: SortKey
    let indented: Bool
    let monitor: SystemMonitor

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: IconCache.shared.icon(forPath: proc.path))
                .opacity(indented ? 0.7 : 1)
            Text(proc.name)
                .font(.system(size: 11.5))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(indented ? .secondary : .primary)
                .help(proc.path.isEmpty ? proc.name : proc.path)
            Text(String(proc.pid))
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            if hovering { RowActions { actions } }
            UsageColumns(cpu: proc.cpu, memory: proc.memory, highlight: indented ? nil : highlight)
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.leading, indented ? 26 : 0)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(hovering ? rowHoverFill : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { actions }
    }

    @ViewBuilder
    private var actions: some View {
        Button("Quit \(proc.name)") {
            kill(pids: [proc.pid], signal: SIGTERM, thenRefresh: monitor)
        }
        Button("Force Kill", role: .destructive) {
            kill(pids: [proc.pid], signal: SIGKILL, thenRefresh: monitor)
        }
    }
}
