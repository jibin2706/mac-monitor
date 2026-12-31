import XCTest
@testable import MacMonitor

final class GroupingTests: XCTestCase {
    private func process(_ pid: Int32, under responsible: Int32, command: String? = nil, folder: String = "",
                         group: String, cpu: Double = 0, memory: UInt64 = 0, disk: Double = 0,
                         measured: Bool = true) -> ProcessSample {
        ProcessSample(pid: pid, responsiblePid: responsible, name: "pid \(pid)", path: "", cpu: cpu,
                      memory: memory, diskRate: disk, measured: measured, command: command,
                      commandFolder: folder, groupName: group, groupPath: "")
    }

    private func groups(_ processes: [ProcessSample]) -> [String: ProcessGroup] {
        Dictionary(uniqueKeysWithValues: ProcessGroup.grouping(processes).map { ($0.name, $0) })
    }

    func testHelpersRollUpUnderTheirApp() {
        let chrome = groups([
            process(10, under: 10, group: "Google Chrome", cpu: 1.5, memory: 300, disk: 10),
            process(11, under: 10, group: "Google Chrome", cpu: 2.5, memory: 700, disk: 30),
        ])["Google Chrome"]

        XCTAssertEqual(chrome?.members.map(\.pid), [10, 11])
        XCTAssertEqual(chrome?.cpu, 4)
        XCTAssertEqual(chrome?.memory, 1000)
        XCTAssertEqual(chrome?.diskRate, 40)
    }

    func testShellCommandGetsItsOwnGroupApartFromTheTerminal() {
        let all = groups([
            process(5, under: 5, group: "Terminal", memory: 100),
            process(6, under: 5, group: "Terminal", memory: 10),
            process(20, under: 5, command: "node", group: "node (via Terminal)", memory: 900),
            process(21, under: 5, command: "node", group: "node (via Terminal)", memory: 50),
        ])

        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all["Terminal"]?.memory, 110)
        XCTAssertEqual(all["node (via Terminal)"]?.memory, 950)
    }

    /// Two dev servers started from two tabs of one terminal.
    func testSameCommandInAnotherFolderIsAnotherGroup() {
        let all = groups([
            process(20, under: 5, command: "node", folder: "/code/api", group: "node in api (via Terminal)", memory: 900),
            process(21, under: 5, command: "node", folder: "/code/api", group: "node in api (via Terminal)", memory: 50),
            process(30, under: 5, command: "node", folder: "/code/web", group: "node in web (via Terminal)", memory: 400),
        ])

        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all["node in api (via Terminal)"]?.memory, 950)
        XCTAssertEqual(all["node in web (via Terminal)"]?.memory, 400)
    }

    func testShortNameDropsOnlyAShellCommandsVia() {
        let all = ProcessGroup.grouping([
            process(20, under: 5, command: "node", folder: "/code/api", group: "node in api (via Terminal)"),
            process(40, under: 40, group: "Thing (via nothing)"),
        ]).map(\.shortName).sorted()

        XCTAssertEqual(all, ["Thing (via nothing)", "node in api"])
    }

    func testFolderIsNamedByItsLastPartUnlessItIsNoProject() {
        XCTAssertEqual(ProcessSampler.folderLabel("/Users/someone/code/my-api"), "my-api")
        XCTAssertNil(ProcessSampler.folderLabel(NSHomeDirectory()))
        XCTAssertNil(ProcessSampler.folderLabel("/"))
        XCTAssertNil(ProcessSampler.folderLabel(""), "unreadable")
    }

    func testGroupCountsAsMeasuredIfAnyMemberCouldBeRead() {
        let all = groups([
            process(30, under: 30, group: "WindowServer", measured: false),
            process(40, under: 40, group: "Docker", cpu: 3),
            process(41, under: 40, group: "Docker", measured: false),
        ])

        XCTAssertEqual(all["WindowServer"]?.measured, false)
        XCTAssertEqual(all["Docker"]?.measured, true)
    }
}

final class CulpritTests: XCTestCase {
    private func group(_ name: String, pid: Int32, cpu: Double = 0, memory: UInt64 = 0, disk: Double = 0) -> ProcessGroup {
        ProcessGroup(key: GroupKey(responsiblePid: pid, command: nil), name: name, path: "", cpu: cpu,
                     memory: memory, diskRate: disk, measured: true, members: [])
    }

    func testKeepsTheHeaviestByCPUMemoryAndDiskOnly() {
        let megabyte = 1_048_576.0
        var all = [
            group("busy", pid: 1, cpu: 40, memory: 10),
            group("big", pid: 2, cpu: 0.1, memory: 9000),
            group("writer", pid: 3, cpu: 0.2, memory: 20, disk: 5 * megabyte),
            group("big and busy", pid: 4, cpu: 12, memory: 8000),
            group("third biggest", pid: 5, cpu: 0, memory: 7000),
        ]
        // The long tail a real machine has: small, idle, barely touching disk.
        all += (100..<140).map { group("idle \($0)", pid: $0, cpu: 0.5, memory: 5, disk: 1000) }

        XCTAssertEqual(Culprit.top(of: all).map(\.name), ["busy", "big and busy", "writer", "big", "third biggest"])
    }
}

final class RingBufferTests: XCTestCase {
    func testKeepsInsertionOrderUntilFull() {
        var buffer = RingBuffer<Int>(capacity: 3)
        buffer.append(1)
        buffer.append(2)

        XCTAssertEqual(buffer.elements, [1, 2])
    }

    func testOverwritesTheOldestOnceFull() {
        var buffer = RingBuffer<Int>(capacity: 3)
        (1...5).forEach { buffer.append($0) }

        XCTAssertEqual(buffer.elements, [3, 4, 5])
        XCTAssertEqual(buffer.count, 3)
    }
}

final class TriggerTests: XCTestCase {
    private func triggers(cpu: Double = 5, _ configure: (inout HealthStats) -> Void = { _ in }) -> Set<Trigger> {
        var health = HealthStats()
        configure(&health)
        return Trigger.active(in: HistoryEntry(time: Date(), cpu: cpu, memoryUsedFraction: 0.5, health: health,
                                               culprits: [], unattributedCPU: 0))
    }

    func testCalmMachineTripsNothing() {
        XCTAssertEqual(triggers(), [])
        XCTAssertEqual(triggers(cpu: 79.9), [])
        XCTAssertEqual(triggers { $0.thermal = .fair }, [])
        XCTAssertEqual(triggers { $0.swapOutRate = 1_048_576 }, [], "under 2 MB/s is ordinary paging")
    }

    func testEachSignalTripsAtItsThreshold() {
        XCTAssertEqual(triggers(cpu: 80), [.cpu])
        XCTAssertEqual(triggers { $0.pressure = .warning }, [.pressure])
        XCTAssertEqual(triggers { $0.thermal = .serious }, [.thermal])
        XCTAssertEqual(triggers { $0.swapInRate = 1_048_576; $0.swapOutRate = 1_048_576 }, [.swap],
                       "swap in and out count together")
    }
}

final class FormattingTests: XCTestCase {
    func testRates() {
        XCTAssertEqual(SystemMonitor.rate(500), "0")
        XCTAssertEqual(SystemMonitor.rate(2048), "2 KB/s")
        XCTAssertEqual(SystemMonitor.rate(3 * 1_048_576), "3.0 MB/s")
    }

    func testByteCounts() {
        XCTAssertEqual(SystemMonitor.compactBytes(5 << 20), "5.0 MB")
        XCTAssertEqual(SystemMonitor.compactBytes(50 << 20), "50 MB")
        XCTAssertEqual(SystemMonitor.compactBytes(2 << 30), "2.00 GB")
        XCTAssertEqual(SystemMonitor.gigabytes(8 << 30), "8.0G")
    }
}
