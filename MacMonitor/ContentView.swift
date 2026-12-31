import SwiftUI

enum SortKey: String, CaseIterable {
    case cpu = "CPU"
    case memory = "Memory"
}

enum Pane: String, CaseIterable {
    case now = "Now"
    case history = "Last 10 min"
    case slowdowns = "Slowdowns"

    var symbol: String {
        switch self {
        case .now: "bolt.fill"
        case .history: "chart.xyaxis.line"
        case .slowdowns: "tortoise.fill"
        }
    }
}

/// A sentence shown in the footer for a few seconds, when something the
/// user asked for didn't happen.
struct Notice: Equatable {
    let text: String
    let id = UUID()
}

/// What a row asks for when Quit or Force Kill is chosen on it.
typealias StopAction = (_ pids: [Int32], _ name: String, _ force: Bool) -> Void

struct ContentView: View {
    @ObservedObject var monitor: SystemMonitor
    @State private var pane: Pane
    @State private var sortBy: SortKey = .cpu
    @State private var filter = ""
    @State private var expanded: Set<GroupKey> = []
    @State private var notice: Notice?
    @State private var launchAtLogin = LoginItem.isOn
    @FocusState private var filterFocused: Bool
    @Namespace private var tabNamespace
    @AppStorage("groupByApp") private var groupByApp = true
    @AppStorage(MenuBarStyle.defaultsKey) private var menuBarStyle = MenuBarStyle.gauge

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

    private func stop(_ pids: [Int32], _ name: String, force: Bool) {
        let refused = force ? Stop.forceKill(pids) : Stop.quit(pids)
        if refused == pids.count {
            notice = Notice(text: "Can't stop \(name): it runs as another user")
        } else if refused > 0 {
            notice = Notice(text: "Part of \(name) runs as another user and was left running")
        }
        // Give the process a moment to exit before resampling.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            monitor.refresh()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(12)
            Divider()
            tabs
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
        .onAppear {
            monitor.popoverVisible = true
            launchAtLogin = LoginItem.isOn  // it can be changed in System Settings too
        }
        .onDisappear { monitor.popoverVisible = false }
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                cpuTile
                memoryTile
            }
            healthGrid
        }
    }

    /// Icon tabs with a pill that slides to the selected one. Slowdowns
    /// shows a dot while one is being logged.
    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(Array(Pane.allCases.enumerated()), id: \.element) { index, target in
                let selected = pane == target
                Button { pane = target } label: {
                    HStack(spacing: 5) {
                        Image(systemName: target.symbol)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                        Text(target.rawValue)
                            .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                        if target == .slowdowns, monitor.incidents.isOngoing {
                            Circle().fill(.orange).frame(width: 6, height: 6)
                        }
                    }
                    .foregroundStyle(selected ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.primary.opacity(0.13))
                                .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
                                .matchedGeometryEffect(id: "selection", in: tabNamespace)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(target.rawValue) (⌘\(index + 1))")
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.055)))
        .animation(.snappy(duration: 0.25), value: pane)
    }

    private var cpuTint: Color {
        monitor.cpu.total >= 90 ? .red : monitor.cpu.total >= 70 ? .orange : .blue
    }

    private var memoryTint: Color {
        monitor.memory.usedFraction > 0.85 ? .orange : .green
    }

    private var cpuTile: some View {
        Tile {
            TileTitle(title: "CPU", symbol: "cpu", tint: cpuTint)
            HStack(alignment: .bottom, spacing: 4) {
                BigPercent(value: monitor.cpu.total)
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 2) {
                    statLine("User", String(format: "%.1f%%", monitor.cpu.user))
                    statLine("System", String(format: "%.1f%%", monitor.cpu.system))
                }
                .padding(.bottom, 4)
            }
            .frame(height: 40, alignment: .bottom)
            Sparkline(values: monitor.history.elements.map(\.cpu), capacity: monitor.history.capacity, tint: cpuTint)
                .frame(height: 24)
                .help("CPU over the last 10 minutes")
        }
    }

    private var memoryTile: some View {
        let m = monitor.memory
        return Tile {
            TileTitle(title: "Memory", symbol: "memorychip", tint: memoryTint)
            HStack(alignment: .bottom, spacing: 4) {
                BigPercent(value: m.usedFraction * 100)
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach(memorySegments, id: \.label) { segment in
                        statLine(segment.label, SystemMonitor.gigabytes(segment.bytes),
                                 swatch: memoryTint.opacity(segment.opacity))
                    }
                }
                .padding(.bottom, 2)
            }
            .frame(height: 40, alignment: .bottom)
            VStack(alignment: .leading, spacing: 4) {
                GeometryReader { geo in
                    HStack(spacing: 1) {
                        ForEach(memorySegments, id: \.label) { segment in
                            Rectangle()
                                .fill(memoryTint.opacity(segment.opacity).gradient)
                                .frame(width: max(0, min(1, segment.fraction)) * geo.size.width)
                        }
                        Spacer(minLength: 0)
                    }
                    .background(Color.primary.opacity(0.1))
                    .clipShape(Capsule())
                }
                .frame(height: 7)
                Text("\(SystemMonitor.gigabytes(m.available)) available of \(SystemMonitor.gigabytes(m.total))")
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(height: 24, alignment: .bottom)
            .help("Used \(SystemMonitor.gigabytes(m.used)) · truly free \(SystemMonitor.gigabytes(m.free))")
        }
    }

    private func statLine(_ label: String, _ value: String, swatch: Color? = nil) -> some View {
        HStack(spacing: 4) {
            if let swatch {
                RoundedRectangle(cornerRadius: 1.5).fill(swatch).frame(width: 6, height: 6)
            }
            Text(label).foregroundStyle(.secondary)
            Text(value).foregroundStyle(.primary.opacity(0.85))
        }
        .font(.system(size: 9.5).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
    }

    /// What "used" is made of, drawn as shades of one colour in the bar
    /// and named in the legend beside it.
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
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                healthItem("Pressure", h.pressure.label, status: true,
                           alert: h.pressure == .critical ? .red : h.pressure == .warning ? .orange : nil)
                healthItem("Swap", "\(SystemMonitor.gigabytes(h.swapUsed)) · in \(SystemMonitor.rate(h.swapInRate)) · out \(SystemMonitor.rate(h.swapOutRate))",
                           alert: swapping ? .orange : nil)
            }
            GridRow {
                healthItem("Thermal", h.thermal.label, status: true,
                           alert: h.thermal == .critical ? .red : h.thermal == .serious ? .orange : nil)
                healthItem("Disk", "R \(SystemMonitor.rate(h.diskReadRate)) · W \(SystemMonitor.rate(h.diskWriteRate))",
                           alert: nil)
            }
        }
        .padding(.horizontal, 2)
    }

    /// - Parameter status: lead with a traffic-light dot, for the two
    ///   readings that are a verdict rather than a quantity.
    private func healthItem(_ label: String, _ value: String, status: Bool = false, alert: Color?) -> some View {
        HStack(spacing: 4) {
            if status {
                Circle().fill(alert ?? .green).frame(width: 6, height: 6)
            }
            Text(label).foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(alert ?? .primary.opacity(0.85))
                .fontWeight(alert == nil ? .regular : .semibold)
                .lineLimit(1)
        }
        .font(.system(size: 10).monospacedDigit())
        .frame(maxWidth: .infinity, alignment: .leading)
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
        let groups = groupByApp ? self.groups : []
        let flat = groupByApp ? [] : Array(sortMembers(filteredProcesses).prefix(60))
        // Bars compare rows with each other. CPU keeps a 25% floor so that
        // an idle machine doesn't draw its busiest 1% as a full bar.
        let scale: Double = switch sortBy {
        case .cpu: max(25, groups.first?.cpu ?? flat.first?.cpu ?? 0)
        case .memory: Double(max(1, groups.first?.memory ?? flat.first?.memory ?? 0))
        }
        let share = { (cpu: Double, memory: UInt64) in
            (sortBy == .cpu ? cpu : Double(memory)) / scale
        }
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(groups) { group in
                    GroupRow(
                        group: group,
                        highlight: sortBy,
                        share: share(group.cpu, group.memory),
                        isExpanded: expanded.contains(group.key),
                        stop: stop,
                        toggle: {
                            if expanded.contains(group.key) {
                                expanded.remove(group.key)
                            } else {
                                expanded.insert(group.key)
                            }
                        })
                    if expanded.contains(group.key), group.members.count > 1 {
                        ForEach(group.members) { proc in
                            ProcessRow(proc: proc, highlight: sortBy, share: 0, indented: true, stop: stop)
                        }
                    }
                    Divider().opacity(0.4)
                }
                ForEach(flat) { proc in
                    ProcessRow(proc: proc, highlight: sortBy, share: share(proc.cpu, proc.memory),
                               indented: false, stop: stop)
                    Divider().opacity(0.4)
                }
            }
        }
    }

    /// Names the runaway when that is all that is wrong: there is one
    /// process to go and look at, which a slowdown seldom comes down to.
    private var ongoingText: String {
        guard let runaway = monitor.runaways.first,
              monitor.history.last.map(Trigger.active) == [.runaway] else {
            return "Slowdown in progress, being logged"
        }
        let duration = Incident.text(forDuration: Date().timeIntervalSince(runaway.since))
        return "Busy for \(duration): \(runaway.name)"
    }

    private var footer: some View {
        HStack {
            if let notice {
                HStack(spacing: 4) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    Text(notice.text)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 10))
                .help(notice.text)
                .task(id: notice.id) {
                    try? await Task.sleep(for: .seconds(6))
                    if !Task.isCancelled { self.notice = nil }
                }
            } else if monitor.incidents.isOngoing {
                Button { pane = .history } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(ongoingText)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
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
            Menu {
                Picker("Menu bar shows", selection: $menuBarStyle) {
                    ForEach(MenuBarStyle.allCases, id: \.self) { Text($0.title) }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: { on in
                    if let problem = LoginItem.set(on) { notice = Notice(text: problem) }
                    launchAtLogin = LoginItem.isOn
                }))
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Settings")
            .onChange(of: menuBarStyle) { monitor.updateLabel() }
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
    /// False for processes this app isn't allowed to read: a dash then,
    /// because "0.0%" would claim they are idle.
    let measured: Bool
    let highlight: SortKey?

    var body: some View {
        if measured {
            Text(String(format: "%.1f%%", cpu))
                .foregroundStyle(cpu >= 50 ? AnyShapeStyle(.red) : cpu >= 25 ? AnyShapeStyle(.orange)
                                 : highlight == .cpu ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 58, alignment: .trailing)
            Text(SystemMonitor.compactBytes(memory))
                .foregroundStyle(highlight == .memory ? .primary : .secondary)
                .frame(width: 76, alignment: .trailing)
        } else {
            Group {
                Text("—").frame(width: 58, alignment: .trailing)
                Text("—").frame(width: 76, alignment: .trailing)
            }
            .foregroundStyle(.tertiary)
            .help("Owned by another user (usually a system daemon), so MacMonitor can't read its usage itself. It asks ps, but only while such processes and the kernel use \(Int(SystemMonitor.unattributedWorthNaming))% of the CPU or more between them.")
        }
    }
}

/// What the row menus offer besides stopping things.
@MainActor
private enum RowTools {
    /// Several are separated by spaces, ready to follow `kill` in a terminal.
    static func copy(_ pids: [Int32]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pids.map { String($0) }.joined(separator: " "), forType: .string)
    }

    /// - Parameter wholeApp: select the app the executable is part of,
    ///   rather than the file deep inside it.
    static func reveal(_ path: String, wholeApp: Bool) {
        let target = wholeApp ? path.enclosingApp ?? path : path
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target)])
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
        .help("Copy PID, reveal in Finder, quit or force kill")
    }
}

/// Hover highlight plus a faint bar showing the row's share of whatever
/// the list is sorted by. The bar jumps to its new width on a refresh:
/// while any SwiftUI animation runs, every frame redraws all of the
/// popover's text, so a 0.3 s glide cost several times the refresh itself.
private struct RowBackground: View {
    let share: Double
    let tint: Color
    let hovering: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Color.primary.opacity(hovering ? 0.07 : 0)
                LinearGradient(colors: [tint.opacity(0.05), tint.opacity(0.22)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: max(0, min(1, share)) * geo.size.width)
            }
        }
    }
}

/// Rounded card that holds one headline reading.
private struct Tile<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6, content: content)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.055)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07)))
    }
}

private struct TileTitle: View {
    let title: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct BigPercent: View {
    let value: Double

    var body: some View {
        let whole = Int(value.rounded())
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            // No rolling-digit transition: each frame of it rasterises the
            // digits at another size, and CoreGraphics keeps every one of
            // those glyph bitmaps. That was 60 MB within three refreshes.
            Text("\(whole)")
                .font(.system(size: 28, weight: .semibold, design: .rounded).monospacedDigit())
            Text("%")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }
}

/// CPU over the history window, newest at the right edge.
private struct Sparkline: View {
    let values: [Double]
    let capacity: Int
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height - 1
            // Scaled to its own peak (but never zoomed in past 30%), since
            // this is about shape; the History tab has the honest axis.
            let top = max(30, values.max() ?? 0)
            let point = { (i: Int) in
                CGPoint(x: w - CGFloat(values.count - 1 - i) / CGFloat(max(1, capacity - 1)) * w,
                        y: h - CGFloat(values[i] / top) * h + 0.5)
            }
            let line = Path { path in
                for i in values.indices {
                    if i == 0 { path.move(to: point(i)) } else { path.addLine(to: point(i)) }
                }
            }
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: h + 0.5))
                    path.addLine(to: CGPoint(x: w, y: h + 0.5))
                }
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                if values.count > 1 {
                    Path { path in
                        path.addPath(line)
                        path.addLine(to: CGPoint(x: w, y: h + 0.5))
                        path.addLine(to: CGPoint(x: point(0).x, y: h + 0.5))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [tint.opacity(0.4), tint.opacity(0.03)],
                                         startPoint: .top, endPoint: .bottom))
                    line.stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
        }
    }
}

private struct GroupRow: View {
    let group: ProcessGroup
    let highlight: SortKey
    let share: Double
    let isExpanded: Bool
    let stop: StopAction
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
            ProcessIcon(path: group.path)
            name
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .help(group.key.folder.isEmpty ? group.name
                      : "\(group.name)\n\((group.key.folder as NSString).abbreviatingWithTildeInPath)")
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
            UsageColumns(cpu: group.cpu, memory: group.memory, measured: group.measured, highlight: highlight)
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(RowBackground(share: share, tint: highlight == .cpu ? .blue : .green, hovering: hovering))
        .contentShape(Rectangle())
        .onTapGesture { if expandable { toggle() } }
        .onHover { hovering = $0 }
        .contextMenu { actions }
        .accessibilityAddTraits(expandable ? .isButton : [])
    }

    /// A shell command's name drops "(via Terminal)" when the row is too
    /// narrow for it: the command and its folder are what tell it from the
    /// next one. What still doesn't fit is cut at the end, for the same reason.
    @ViewBuilder
    private var name: some View {
        if group.key.command == nil {
            Text(group.name).truncationMode(.middle)
        } else {
            ViewThatFits(in: .horizontal) {
                Text(group.name)
                Text(group.shortName).truncationMode(.tail)
            }
        }
    }

    /// An app is its main process, which is the one to ask to quit and the
    /// pid worth having; a shell command has no such leader, so it is
    /// every member.
    private var leaders: [Int32] {
        group.key.command == nil ? [group.key.responsiblePid] : group.members.map(\.pid)
    }

    @ViewBuilder
    private var actions: some View {
        Button(leaders.count > 1 ? "Copy PIDs" : "Copy PID") { RowTools.copy(leaders) }
        if !group.path.isEmpty {
            Button("Reveal in Finder") { RowTools.reveal(group.path, wholeApp: true) }
        }
        Divider()
        Button("Quit \(group.name)") { stop(leaders, group.name, false) }
        Button(expandable ? "Force Kill All (\(group.members.count) processes)" : "Force Kill", role: .destructive) {
            stop(group.members.map(\.pid), group.name, true)
        }
    }
}

private struct ProcessRow: View {
    let proc: ProcessSample
    let highlight: SortKey
    let share: Double
    let indented: Bool
    let stop: StopAction

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            ProcessIcon(path: proc.path)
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
            UsageColumns(cpu: proc.cpu, memory: proc.memory, measured: proc.measured,
                         highlight: indented ? nil : highlight)
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.leading, indented ? 26 : 0)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(RowBackground(share: share, tint: highlight == .cpu ? .blue : .green, hovering: hovering))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { actions }
    }

    @ViewBuilder
    private var actions: some View {
        Button("Copy PID") { RowTools.copy([proc.pid]) }
        if !proc.path.isEmpty {
            Button("Reveal in Finder") { RowTools.reveal(proc.path, wholeApp: false) }
        }
        Divider()
        Button("Quit \(proc.name)") {
            stop([proc.pid], proc.name, false)
        }
        Button("Force Kill", role: .destructive) {
            stop([proc.pid], proc.name, true)
        }
    }
}
