import Foundation

public protocol ProcessChecker: Sendable {
    /// Start time of a running process, or nil if it does not exist.
    func startTime(of pid: Int32) -> Double?
}

extension ProcessChecker {
    /// True if `pid` is running and (when known) is the same process that started at `startedAt`.
    public func isAlive(_ pid: Int32, startedAt: Double?) -> Bool {
        guard let actual = startTime(of: pid) else { return false }
        guard let expected = startedAt else { return true }
        return abs(actual - expected) < 0.001
    }
}

public struct SystemProcessChecker: ProcessChecker {
    public init() {}

    public func startTime(of pid: Int32) -> Double? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            // Fall back to kill(0): EPERM still means "exists".
            if kill(pid, 0) == 0 || errno == EPERM { return 0 }
            return nil
        }
        let tv = info.kp_proc.p_un.__p_starttime
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    }
}
