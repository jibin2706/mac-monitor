import AppKit

/// Stops processes for the row menus. Both actions return how many of the
/// processes macOS refused to let this app touch, which is what happens
/// with another user's (a root daemon). One that has already exited is not
/// a failure.
enum Stop {
    /// An app with a Dock icon is asked the way ⌘Q asks it, so that it can
    /// still offer to save what is open; SIGTERM would end it on the spot.
    /// Everything else gets SIGTERM, as nothing else is sure to reach it.
    @MainActor
    static func quit(_ pids: [Int32]) -> Int {
        pids.filter { pid in
            if let app = NSRunningApplication(processIdentifier: pid),
               app.activationPolicy == .regular, app.terminate() {
                return false
            }
            return !send(SIGTERM, to: pid)
        }.count
    }

    static func forceKill(_ pids: [Int32]) -> Int {
        pids.filter { !send(SIGKILL, to: $0) }.count
    }

    /// False only when the signal was refused.
    static func send(_ signal: Int32, to pid: Int32) -> Bool {
        // Zero and below address whole process groups, this app's included.
        guard pid > 0 else { return true }
        return kill(pid, signal) == 0 || errno != EPERM
    }
}
