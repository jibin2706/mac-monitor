import XCTest
@testable import MacMonitor

/// Drives the recorder the way the monitor's timer does, one entry per
/// tick, against a log file in a temporary directory.
final class IncidentRecorderTests: XCTestCase {
    private let tick = SystemMonitor.refreshInterval
    private var logURL: URL!
    private var recorder: IncidentRecorder!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMonitorTests-\(UUID().uuidString)")
            .appendingPathComponent("incidents.jsonl")
        recorder = IncidentRecorder(logURL: logURL)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: logURL.deletingLastPathComponent())
    }

    private func feed(_ ticks: Int, cpu: Double, health: HealthStats = HealthStats(), culprits: [Culprit] = [],
                      runaways: [Runaway] = []) {
        for _ in 0..<ticks {
            now += tick
            recorder.record(HistoryEntry(time: now, cpu: cpu, memoryUsedFraction: 0.5, health: health,
                                         culprits: culprits, unattributedCPU: 0, runaways: runaways))
        }
    }

    private func busy(_ ticks: Int, culprits: [Culprit] = []) { feed(ticks, cpu: 95, culprits: culprits) }
    private func calm(_ ticks: Int) { feed(ticks, cpu: 5) }
    private func sleep(hours: Double) { now += hours * 3600 }

    /// What is on disk, oldest first.
    private var logged: [Incident] { IncidentRecorder.load(from: logURL) }

    // MARK: - What counts as a slowdown

    func testSustainedSlowdownIsLoggedOnce() {
        let start = now
        busy(6)
        calm(2)

        XCTAssertEqual(logged.count, 1)
        XCTAssertEqual(logged.first?.start, start)
        XCTAssertEqual(logged.first?.duration, 30)
        XCTAssertEqual(logged.first?.triggers, [.cpu])
        XCTAssertEqual(logged.first?.peakCPU, 95)
        XCTAssertEqual(recorder.recent.map(\.duration), [30])
        XCTAssertFalse(recorder.isOngoing)
    }

    func testBlipIsNotLogged() {
        busy(2)
        calm(1)

        XCTAssertTrue(logged.isEmpty)
        XCTAssertFalse(recorder.isOngoing)
    }

    func testOngoingFromTheThirdBusyTickUntilTwoCalmOnes() {
        busy(2)
        XCTAssertFalse(recorder.isOngoing)
        busy(1)
        XCTAssertTrue(recorder.isOngoing)
        calm(1)
        XCTAssertTrue(recorder.isOngoing, "one calm tick is not the end")
        calm(1)
        XCTAssertFalse(recorder.isOngoing)
        XCTAssertEqual(logged.count, 1)
    }

    func testOneCalmTickDoesNotSplitASlowdown() {
        busy(3)
        calm(1)
        busy(3)
        calm(2)

        XCTAssertEqual(logged.map(\.duration), [35])
    }

    // MARK: - Sleep

    func testSleepSplitsASlowdownInsteadOfStretchingIt() {
        busy(4)
        sleep(hours: 8)
        busy(4)
        calm(2)

        XCTAssertEqual(logged.map(\.duration), [20, 20])
        XCTAssertEqual(recorder.recent.count, 2)
    }

    func testBlipBeforeSleepPlusOneBusyTickAfterIsNotASlowdown() {
        busy(2)
        sleep(hours: 8)
        busy(1)
        calm(2)

        XCTAssertTrue(logged.isEmpty)
    }

    // MARK: - Long slowdowns

    func testLongSlowdownIsChunkedOnDiskAndShownWhole() {
        let start = now
        busy(60)
        XCTAssertEqual(logged.count, 1, "the first five minutes are on disk already")
        XCTAssertTrue(recorder.isOngoing, "and it is still going")

        busy(72)
        calm(2)

        XCTAssertEqual(logged.map(\.duration), [300, 300, 60])
        XCTAssertEqual(recorder.recent.count, 1)
        XCTAssertEqual(recorder.recent.first?.start, start)
        XCTAssertEqual(recorder.recent.first?.duration, 660)
        XCTAssertEqual(recorder.recent.first?.durationText, "11 min")
    }

    func testTailAfterAChunkIsLoggedHoweverShort() {
        busy(61)
        calm(2)

        XCTAssertEqual(logged.map(\.duration), [300, 5])
        XCTAssertEqual(recorder.recent.map(\.duration), [305])
    }

    func testCalmRightAfterAChunkEndsTheSlowdown() {
        busy(60)
        calm(2)

        XCTAssertEqual(logged.map(\.duration), [300])
        XCTAssertFalse(recorder.isOngoing)
    }

    func testReloadJoinsChunksAndListsNewestFirst() {
        busy(3)
        calm(12)
        busy(70)
        calm(2)

        let reloaded = IncidentRecorder(logURL: logURL)
        XCTAssertEqual(reloaded.recent.map(\.duration), [350, 15])
    }

    // MARK: - Who gets the blame

    private let apps = [
        Culprit(name: "Xcode", cpu: 60, memory: 2 << 30, diskRate: 0),
        Culprit(name: "Google Chrome", cpu: 0.3, memory: 6 << 30, diskRate: 0),
        Culprit(name: "node (via Terminal)", cpu: 20, memory: 500 << 20, diskRate: 0),
    ]

    func testCPUSlowdownRanksByCPUAndDropsIdleApps() {
        busy(3, culprits: apps)
        calm(2)

        XCTAssertEqual(logged.first?.culprits.map(\.name), ["Xcode", "node (via Terminal)"])
    }

    func testMemorySlowdownRanksByMemory() {
        var health = HealthStats()
        health.pressure = .warning
        feed(3, cpu: 10, health: health, culprits: apps)
        calm(2)

        XCTAssertEqual(logged.first?.triggers, [.pressure])
        XCTAssertEqual(logged.first?.headline, "memory pressure warning")
        XCTAssertEqual(logged.first?.culprits.map(\.name), ["Google Chrome", "Xcode", "node (via Terminal)"])
    }

    // MARK: - Runaway processes

    /// By the time one counts as a runaway it has been at it for ten minutes.
    func testRunawayIsLoggedFromWhenItBeganAndRankedByCPU() throws {
        let began = now - 600
        feed(4, cpu: 14, culprits: apps, runaways: [Runaway(name: "node (via Terminal)", since: began)])
        calm(2)

        let incident = try XCTUnwrap(logged.first)
        XCTAssertEqual(incident.start, began)
        XCTAssertEqual(incident.duration, 620)
        XCTAssertEqual(incident.triggers, [.runaway])
        XCTAssertEqual(incident.runaways, ["node (via Terminal)"])
        XCTAssertEqual(incident.headline, "runaway process: node (via Terminal)")
        XCTAssertEqual(incident.culprits.map(\.name), ["Xcode", "node (via Terminal)"])
    }

    func testLongRunawayIsStillOneSlowdownAcrossItsChunks() {
        let began = now - 600
        feed(61, cpu: 14, runaways: [Runaway(name: "node", since: began)])
        calm(2)

        XCTAssertEqual(logged.map(\.duration), [900, 5], "only the first chunk reaches back")
        XCTAssertEqual(recorder.recent.map(\.start), [began])
        XCTAssertEqual(recorder.recent.map(\.duration), [905])
        XCTAssertEqual(recorder.recent.first?.runaways, ["node"])
    }

    func testOtherSlowdownsAreLoggedWithoutAWordAboutRunaways() throws {
        busy(3)
        calm(2)

        XCTAssertNil(logged.first?.runaways)
        XCTAssertFalse(try String(contentsOf: logURL, encoding: .utf8).contains("runaway"))
    }

    func testCulpritsAreAveragedOverTheSlowdown() {
        busy(2, culprits: [Culprit(name: "Xcode", cpu: 90, memory: 1 << 30, diskRate: 0)])
        busy(2, culprits: [Culprit(name: "Xcode", cpu: 30, memory: 3 << 30, diskRate: 0)])
        calm(2)

        let xcode = logged.first?.culprits.first
        XCTAssertEqual(xcode?.cpu, 60)
        XCTAssertEqual(xcode?.memory, 3 << 30, "memory is the peak, not the average")
    }

    // MARK: - Joining chunks

    private func incident(start: TimeInterval, duration: TimeInterval, triggers: [Trigger] = [.cpu],
                          peakCPU: Double = 90, pressure: String = "Normal", culprits: [Culprit] = []) -> Incident {
        Incident(start: Date(timeIntervalSince1970: start), duration: duration, triggers: triggers,
                 peakCPU: peakCPU, peakPressure: pressure, peakThermal: "Nominal", swapUsed: 0,
                 peakSwapRate: 0, peakDiskRate: 0, unattributedCPU: 0, culprits: culprits)
    }

    func testOnlyAdjacentIncidentsCountAsOneSlowdown() {
        let first = incident(start: 1000, duration: 300)

        XCTAssertTrue(first.isContinued(by: incident(start: 1300, duration: 300)))
        XCTAssertTrue(first.isContinued(by: incident(start: 1305, duration: 300)), "one calm tick between chunks")
        XCTAssertFalse(first.isContinued(by: incident(start: 1310, duration: 300)), "two calm ticks ended it")
        XCTAssertEqual(Incident.coalesced([first, incident(start: 1310, duration: 300)]).count, 2)
    }

    func testJoinedSlowdownTakesPeaksAndWeightsAveragesByDuration() {
        let first = incident(start: 1000, duration: 300, peakCPU: 90,
                             culprits: [Culprit(name: "Xcode", cpu: 60, memory: 1 << 30, diskRate: 0)])
        let second = incident(start: 1300, duration: 100, triggers: [.cpu, .pressure], peakCPU: 99,
                              pressure: "Warning",
                              culprits: [Culprit(name: "Xcode", cpu: 20, memory: 2 << 30, diskRate: 0),
                                         Culprit(name: "node", cpu: 40, memory: 1 << 20, diskRate: 0)])

        let whole = Incident.coalesced([first, second])
        XCTAssertEqual(whole.count, 1)
        XCTAssertEqual(whole[0].start, first.start)
        XCTAssertEqual(whole[0].duration, 400)
        XCTAssertEqual(whole[0].triggers, [.cpu, .pressure])
        XCTAssertEqual(whole[0].peakCPU, 99)
        XCTAssertEqual(whole[0].peakPressure, "Warning")
        XCTAssertEqual(whole[0].culprits.map(\.name), ["Xcode", "node"])
        XCTAssertEqual(whole[0].culprits.map(\.cpu), [50, 10])
        XCTAssertEqual(whole[0].culprits.first?.memory, 2 << 30)
    }

    func testDurationReadsNaturallyAtEveryScale() {
        XCTAssertEqual(incident(start: 0, duration: 45).durationText, "45 s")
        XCTAssertEqual(incident(start: 0, duration: 300).durationText, "5 min")
        XCTAssertEqual(incident(start: 0, duration: 7200).durationText, "2 h")
        XCTAssertEqual(incident(start: 0, duration: 9000).durationText, "2 h 30 min")
    }

    // MARK: - The file

    func testLogOverItsCapKeepsOnlyWholeRecentLines() throws {
        // 1.1 MB of filler, each line a number so that a cut line would show.
        let filler = (0..<11_000).map { String(format: "%099d", $0) }.joined(separator: "\n") + "\n"
        try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try filler.write(to: logURL, atomically: true, encoding: .utf8)

        busy(3)
        calm(2)

        let lines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n")
        XCTAssertLessThan(lines.count, 5_300, "the older half is gone")
        XCTAssertEqual(lines.first?.count, 99, "the cut fell on a line boundary")
        XCTAssertEqual(lines.dropLast().last.map(String.init), String(format: "%099d", 10_999), "the newest lines stayed")
        XCTAssertEqual(logged.count, 1, "and the new incident follows them")
    }
}
