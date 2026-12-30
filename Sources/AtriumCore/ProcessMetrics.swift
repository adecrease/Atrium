import Darwin
import Foundation

/// Live resource telemetry for a single out-of-process external plugin worker.
public struct PluginProcessMetrics: Sendable, Equatable {
    public let pid: Int32
    public let residentMemoryMB: Double
    public let cpuPercent: Double
    public let uptimeSeconds: TimeInterval
    public let restartCount: Int

    public init(
        pid: Int32,
        residentMemoryMB: Double = 0,
        cpuPercent: Double = 0,
        uptimeSeconds: TimeInterval = 0,
        restartCount: Int = 0
    ) {
        self.pid = pid
        self.residentMemoryMB = residentMemoryMB
        self.cpuPercent = cpuPercent
        self.uptimeSeconds = uptimeSeconds
        self.restartCount = restartCount
    }
}

/// Combined Darwin Mach + `libproc` telemetry for Atrium's main app and all running child plugin processes.
public struct ProcessMetricsSnapshot: Sendable, Equatable {
    /// Combined resident RAM (MB) across Atrium.app and all active external plugin processes.
    public let residentMemoryMB: Double
    /// Combined CPU% across Atrium.app and all active external plugin processes.
    public let cpuPercent: Double
    /// Resident RAM (MB) of Atrium.app itself.
    public let appResidentMemoryMB: Double
    /// CPU% of Atrium.app itself.
    public let appCPUPercent: Double
    /// Number of live out-of-process plugin workers included in the totals.
    public let childProcessCount: Int
    /// Main Atrium hub process uptime in seconds.
    public let uptimeSeconds: TimeInterval

    public init(
        residentMemoryMB: Double = 0,
        cpuPercent: Double = 0,
        appResidentMemoryMB: Double? = nil,
        appCPUPercent: Double? = nil,
        childProcessCount: Int = 0,
        uptimeSeconds: TimeInterval = 0
    ) {
        self.residentMemoryMB = residentMemoryMB
        self.cpuPercent = cpuPercent
        self.appResidentMemoryMB = appResidentMemoryMB ?? residentMemoryMB
        self.appCPUPercent = appCPUPercent ?? cpuPercent
        self.childProcessCount = childProcessCount
        self.uptimeSeconds = uptimeSeconds
    }
}

/// Input descriptor describing an active child process to sample.
public struct SampledChildProcessTarget: Sendable, Equatable {
    public let pluginID: String
    public let pid: Int32
    public let startedAt: Date?
    public let restartCount: Int

    public init(pluginID: String, pid: Int32, startedAt: Date?, restartCount: Int) {
        self.pluginID = pluginID
        self.pid = pid
        self.startedAt = startedAt
        self.restartCount = restartCount
    }
}

/// Samples main process + child plugin process resident RAM and delta CPU% using native Mach & `proc_pidinfo`.
public actor ProcessMetricsSampler {
    private struct ChildSampleState {
        let wallTime: Date
        let cpuSeconds: Double
    }

    private let startTime = Date()
    private var lastSampleWallTime: Date?
    private var lastTotalCPUTime: Double?
    private var childStates: [Int32: ChildSampleState] = [:]

    public init() {}

    public func sample(
        childProcesses: [SampledChildProcessTarget] = []
    ) -> (total: ProcessMetricsSnapshot, perPlugin: [String: PluginProcessMetrics]) {
        let now = Date()
        let appMemMB = Self.readResidentMemoryMB()
        let appTotalCPU = Self.readTotalCPUTimeSeconds()

        let appCPUPct: Double
        if let prevWall = lastSampleWallTime,
           let prevCPU = lastTotalCPUTime
        {
            let wallDelta = now.timeIntervalSince(prevWall)
            let cpuDelta = max(0, appTotalCPU - prevCPU)
            appCPUPct = wallDelta > 0.05 ? (cpuDelta / wallDelta) * 100.0 : 0
        } else {
            appCPUPct = 0
        }

        lastSampleWallTime = now
        lastTotalCPUTime = appTotalCPU

        var totalMemMB = appMemMB
        var totalCPUPct = appCPUPct
        var perPlugin: [String: PluginProcessMetrics] = [:]
        var activePIDs: Set<Int32> = []

        for target in childProcesses where target.pid > 0 {
            guard let info = Self.readChildProcessStats(pid: target.pid) else { continue }
            activePIDs.insert(target.pid)

            let childCPUPct: Double
            if let prev = childStates[target.pid] {
                let wallDelta = now.timeIntervalSince(prev.wallTime)
                let cpuDelta = max(0, info.cpuSeconds - prev.cpuSeconds)
                childCPUPct = wallDelta > 0.05 ? (cpuDelta / wallDelta) * 100.0 : 0
            } else {
                childCPUPct = 0
            }
            childStates[target.pid] = ChildSampleState(wallTime: now, cpuSeconds: info.cpuSeconds)

            let uptime = target.startedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
            perPlugin[target.pluginID] = PluginProcessMetrics(
                pid: target.pid,
                residentMemoryMB: info.residentMemoryMB,
                cpuPercent: childCPUPct,
                uptimeSeconds: uptime,
                restartCount: target.restartCount
            )
            totalMemMB += info.residentMemoryMB
            totalCPUPct += childCPUPct
        }

        // Prune exited child PIDs
        childStates = childStates.filter { activePIDs.contains($0.key) }

        let total = ProcessMetricsSnapshot(
            residentMemoryMB: totalMemMB,
            cpuPercent: totalCPUPct,
            appResidentMemoryMB: appMemMB,
            appCPUPercent: appCPUPct,
            childProcessCount: perPlugin.count,
            uptimeSeconds: now.timeIntervalSince(startTime)
        )
        return (total, perPlugin)
    }

    private static func readChildProcessStats(pid: Int32) -> (residentMemoryMB: Double, cpuSeconds: Double)? {
        var taskInfo = proc_taskinfo()
        let expectedSize = Int32(MemoryLayout<proc_taskinfo>.stride)
        let actualSize = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, expectedSize)
        guard actualSize == expectedSize else { return nil }

        let memMB = Double(taskInfo.pti_resident_size) / (1024.0 * 1024.0)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksToNanos: Double = timebase.denom > 0 ? Double(timebase.numer) / Double(timebase.denom) : 1.0
        let totalTicks = Double(taskInfo.pti_total_user) + Double(taskInfo.pti_total_system)
        let cpuSeconds = (totalTicks * ticksToNanos) / 1_000_000_000.0
        return (memMB, cpuSeconds)
    }

    private static func readResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private static func readTotalCPUTimeSeconds() -> Double {
        var threadInfo = task_thread_times_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_thread_times_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &threadInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let user = Double(threadInfo.user_time.seconds) + Double(threadInfo.user_time.microseconds) / 1_000_000.0
        let sys = Double(threadInfo.system_time.seconds) + Double(threadInfo.system_time.microseconds) / 1_000_000.0

        var basicInfo = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let bkr = withUnsafeMutablePointer(to: &basicInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        var termUser = 0.0
        var termSys = 0.0
        if bkr == KERN_SUCCESS {
            termUser = Double(basicInfo.user_time.seconds) + Double(basicInfo.user_time.microseconds) / 1_000_000.0
            termSys = Double(basicInfo.system_time.seconds) + Double(basicInfo.system_time.microseconds) / 1_000_000.0
        }

        return user + sys + termUser + termSys
    }
}
