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
