import XCTest
@testable import MacMonitor

/// These run against the real machine rather than made-up data.
final class ProcessSamplerTests: XCTestCase {
    func testSeesItselfWithRealFigures() throws {
        let sampler = ProcessSampler()
        _ = sampler.sample()  // the first pass only sets the baseline for rates
        let me = try XCTUnwrap(sampler.sample().first { $0.pid == getpid() })

        XCTAssertTrue(me.measured)
        XCTAssertGreaterThan(me.memory, 1 << 20)
        XCTAssertFalse(me.groupName.isEmpty)
    }

    /// What a shell runs is named for the command and the folder it was
    /// run in, not lumped in with every other `sleep` on the machine.
    func testCommandRunFromAShellIsGroupedByItsFolder() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMonitorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The trailing command keeps the shell from handing its pid over to sleep.
        shell.arguments = ["-c", "/bin/sleep 30; true"]
        shell.currentDirectoryURL = folder
        try shell.run()
        addTeardownBlock { shell.terminate() }

        let sampler = ProcessSampler()
        let command = { sampler.sample().first { $0.name == "sleep" && $0.commandFolder.hasSuffix(folder.lastPathComponent) } }
        let deadline = Date().addingTimeInterval(10)
        while command() == nil, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        let sleep = try XCTUnwrap(command())
        // Ending the shell would leave this running to the end of its 30 seconds.
        addTeardownBlock { _ = Stop.forceKill([sleep.pid]) }

        XCTAssertEqual(sleep.command, "sleep")
        XCTAssertTrue(sleep.groupName.hasPrefix("sleep in \(folder.lastPathComponent) (via "), sleep.groupName)
        let itsShell = try XCTUnwrap(sampler.sample().first { $0.pid == shell.processIdentifier })
        XCTAssertNil(itsShell.command, "the shell itself stays with whatever started it")
    }

    /// Volta runs every tool through one executable that `node`, `npm` and
    /// the rest are links to. Here sleep is that executable.
    func testCommandRunThroughAShimIsNamedForWhatWasTyped() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMonitorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("node"),
                                                   withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "./node 30; true"]
        shell.currentDirectoryURL = folder
        try shell.run()
        addTeardownBlock { shell.terminate() }

        let run = { (sampler: ProcessSampler) in
            sampler.sample().first { $0.name == "sleep" && $0.commandFolder.hasSuffix(folder.lastPathComponent) }
        }
        let knowsTheShim = ProcessSampler(shims: ["sleep"])
        let deadline = Date().addingTimeInterval(10)
        while run(knowsTheShim) == nil, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        let found = try XCTUnwrap(run(knowsTheShim))
        addTeardownBlock { _ = Stop.forceKill([found.pid]) }

        XCTAssertEqual(found.name, "sleep", "the process keeps its own name")
        XCTAssertEqual(found.command, "node")
        XCTAssertTrue(found.groupName.hasPrefix("node in \(folder.lastPathComponent) (via "), found.groupName)
        XCTAssertEqual(run(ProcessSampler())?.command, "sleep", "to a sampler that takes it for an ordinary program")
    }

    /// A wrapper script that hands over to the program it wraps keeps its
    /// pid, so the name remembered for that pid has to follow.
    func testRenamesAProcessThatExecsAnotherProgram() throws {
        let wrapper = Process()
        wrapper.executableURL = URL(fileURLWithPath: "/bin/sh")
        wrapper.arguments = ["-c", "/bin/sleep 2; exec /bin/sleep 30"]
        try wrapper.run()
        addTeardownBlock { wrapper.terminate() }
        let pid = wrapper.processIdentifier

        let sampler = ProcessSampler()
        let name = { sampler.sample().first { $0.pid == pid }?.name }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNotEqual(name(), "sleep", "still the shell at this point")

        let deadline = Date().addingTimeInterval(10)
        while name() != "sleep", Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTAssertEqual(name(), "sleep")
    }
}

final class OtherUsersLiveTests: XCTestCase {
    /// launchd is root's, so the sampler can't read it, and `ps` can.
    func testFillsInAProcessOnlyPSCanRead() throws {
        try XCTSkipIf(getuid() == 0, "root can read everything itself")
        let sampler = ProcessSampler()
        let otherUsers = OtherUsersSampler()
        let launchd = { (samples: [ProcessSample]) in samples.first { $0.pid == 1 } }

        var samples = sampler.sample()
        XCTAssertEqual(launchd(samples)?.measured, false)
        XCTAssertEqual(otherUsers.fill(&samples), 0, "nothing to measure from yet")
        XCTAssertEqual(launchd(samples)?.measured, false)

        Thread.sleep(forTimeInterval: 0.5)
        samples = sampler.sample()
        let unread = Set(samples.filter { !$0.measured }.map(\.pid))
        let named = otherUsers.fill(&samples)

        let filled = try XCTUnwrap(launchd(samples))
        XCTAssertTrue(filled.measured)
        XCTAssertGreaterThan(filled.memory, 1 << 20)
        let nowRead = samples.filter { unread.contains($0.pid) && $0.measured }
        XCTAssertGreaterThan(nowRead.count, 20, "the other daemons came with it")
        XCTAssertEqual(named, nowRead.reduce(0) { $0 + $1.cpu }, accuracy: 0.0001,
                       "what it returns is the CPU it has just put names to")
    }
}

@MainActor
final class StopTests: XCTestCase {
    private func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        addTeardownBlock { process.terminate() }
        return process
    }

    func testQuitAsksAPlainProcessWithSIGTERM() throws {
        let process = try sleeper()
        XCTAssertEqual(Stop.quit([process.processIdentifier]), 0)
        process.waitUntilExit()

        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGTERM)
    }

    func testForceKillSendsSIGKILL() throws {
        let process = try sleeper()
        XCTAssertEqual(Stop.forceKill([process.processIdentifier]), 0)
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, SIGKILL)
    }

    /// Signal 0 only checks whether sending would be allowed.
    func testOnlyARefusalCountsAsFailure() throws {
        try XCTSkipIf(getuid() == 0, "root is refused nothing")
        XCTAssertFalse(Stop.send(0, to: 1), "launchd belongs to root")

        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        XCTAssertTrue(Stop.send(0, to: gone.processIdentifier), "already exited is not a refusal")
    }
}

@MainActor
final class MenuBarLabelTests: XCTestCase {
    /// A status item that changes width shoves every item beside it along.
    func testLabelKeepsItsWidthBetweenOneAndTwoDigits() {
        for letters in [false, true] {
            let width = { (cpu: String) in
                MacMonitorApp.labelImage(cpu: cpu, ram: "72%", calmSymbol: nil, letters: letters).size.width
            }
            XCTAssertGreaterThan(width("5%"), 0)
            XCTAssertEqual(width("5%"), width("42%"), accuracy: 0.01, letters ? "letters style" : "icons style")
        }
    }
}
