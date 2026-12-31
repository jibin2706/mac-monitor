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

    func testAnExecutablesAppIsTheOutermostOneAroundIt() {
        XCTAssertEqual("/Applications/Foo.app/Contents/MacOS/Foo".enclosingApp, "/Applications/Foo.app")
        XCTAssertEqual("/Applications/Foo.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper".enclosingApp,
                       "/Applications/Foo.app")
        XCTAssertNil("/opt/homebrew/bin/node".enclosingApp)
        XCTAssertNil("".enclosingApp)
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
        XCTAssertNil(buffer.last)
        buffer.append(1)
        buffer.append(2)

        XCTAssertEqual(buffer.elements, [1, 2])
        XCTAssertEqual(buffer.last, 2)
    }

    func testOverwritesTheOldestOnceFull() {
        var buffer = RingBuffer<Int>(capacity: 3)
        (1...5).forEach { buffer.append($0) }

        XCTAssertEqual(buffer.elements, [3, 4, 5])
        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.last, 5)
    }
}

/// On a machine with eight cores, where one core is 12.5% of the total.
final class RunawayDetectorTests: XCTestCase {
    private var detector = RunawayDetector()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var now = start

    override func setUp() {
        _ = detector.update(with: [], at: now, cores: 8)  // as the monitor's first sample would
    }

    private func process(_ pid: Int32, cpu: Double, group: String = "node in api (via Terminal)") -> ProcessSample {
        ProcessSample(pid: pid, responsiblePid: pid, name: "node", path: "", cpu: cpu, memory: 0, diskRate: 0,
                      measured: true, groupName: group)
    }

    /// One sample every ten seconds, as while the machine is calm.
    @discardableResult
    private func run(samples: Int, _ processes: [ProcessSample]) -> [Runaway] {
        var found: [Runaway] = []
        for _ in 0..<samples {
            now += 10
            found = detector.update(with: processes, at: now, cores: 8)
        }
        return found
    }

    func testACoreKeptBusyForTenMinutesIsARunaway() {
        XCTAssertEqual(run(samples: 59, [process(1, cpu: 12.4)]), [], "not yet")
        XCTAssertEqual(run(samples: 1, [process(1, cpu: 12.4)]),
                       [Runaway(name: "node in api (via Terminal)", since: start)])
        XCTAssertEqual(run(samples: 1, [process(1, cpu: 0.2)]), [], "over as soon as it lets go")
    }

    func testLessThanMostOfACoreNeverCounts() {
        XCTAssertEqual(run(samples: 200, [process(1, cpu: 11)]), [])
    }

    func testABreakStartsTheClockAgain() {
        run(samples: 50, [process(1, cpu: 12.5)])
        run(samples: 1, [process(1, cpu: 3)])

        XCTAssertEqual(run(samples: 59, [process(1, cpu: 12.5)]), [])
        XCTAssertEqual(run(samples: 2, [process(1, cpu: 12.5)]).map(\.since), [start + 510])
    }

    /// Chrome's thirty helpers adding up to a core is Chrome being used.
    func testItIsOneProcessThatHasToHoldTheCoreNotAGroupBetweenThem() {
        let helpers = (1...4).map { process($0, cpu: 5, group: "Google Chrome") }
        XCTAssertEqual(run(samples: 100, helpers), [])
    }

    func testSleepIsNotTimeSpentBusy() {
        run(samples: 50, [process(1, cpu: 12.5)])
        now += 8 * 3600

        XCTAssertEqual(run(samples: 20, [process(1, cpu: 12.5)]), [])
    }

    func testNamedByGroupLongestRunningFirst() {
        run(samples: 10, [process(1, cpu: 13, group: "b")])
        let found = run(samples: 70, [process(1, cpu: 13, group: "b"), process(2, cpu: 25, group: "a"),
                                      process(3, cpu: 13, group: "a")])

        XCTAssertEqual(found, [Runaway(name: "b", since: start), Runaway(name: "a", since: start + 100)])
    }
}

final class TriggerTests: XCTestCase {
    private func triggers(cpu: Double = 5, runaways: [Runaway] = [],
                          _ configure: (inout HealthStats) -> Void = { _ in }) -> Set<Trigger> {
        var health = HealthStats()
        configure(&health)
        return Trigger.active(in: HistoryEntry(time: Date(), cpu: cpu, memoryUsedFraction: 0.5, health: health,
                                               culprits: [], unattributedCPU: 0, runaways: runaways))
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
        XCTAssertEqual(triggers(runaways: [Runaway(name: "node", since: Date())]), [.runaway])
    }
}

final class OtherUsersTests: XCTestCase {
    private let output = """
            1  22:06.08  25888
          616 297:40.44 137952
         1156   1:02:03.50   5520
        garbage line
           77   0:00.26

        """

    func testReadsWhatPSPrints() {
        let read = OtherUsersSampler.parse(output)

        XCTAssertEqual(read.count, 3, "lines that aren't three fields are skipped")
        XCTAssertEqual(read[1], .init(cpuSeconds: 22 * 60 + 6.08, memory: 25888 * 1024))
        XCTAssertEqual(read[616]?.cpuSeconds ?? 0, 297 * 60 + 40.44, accuracy: 0.001)
        XCTAssertEqual(read[1156]?.cpuSeconds, 3723.5, "hours:minutes:seconds")
    }

    func testCPUIsAShareOfTheWholeMachineOverTheTimeBetweenReadings() {
        let second: UInt64 = 1_000_000_000
        let before = OtherUsersSampler.Reading(uptimeNs: 100 * second, processes: OtherUsersSampler.parse(output))
        let after = OtherUsersSampler.Reading(uptimeNs: 110 * second, processes: [
            1: .init(cpuSeconds: 22 * 60 + 6.08, memory: 1),
            616: .init(cpuSeconds: 297 * 60 + 44.44, memory: 1),
            900: .init(cpuSeconds: 5, memory: 1),
        ])

        XCTAssertEqual(after.cpu(of: 1, since: before, cores: 8), 0)
        XCTAssertEqual(after.cpu(of: 616, since: before, cores: 8) ?? 0, 5, accuracy: 0.001,
                       "4 s of CPU in 10 s is 40% of a core, 5% of eight")
        XCTAssertNil(after.cpu(of: 900, since: before, cores: 8), "started in between")
        XCTAssertNil(before.cpu(of: 616, since: after, cores: 8), "readings the wrong way round")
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
