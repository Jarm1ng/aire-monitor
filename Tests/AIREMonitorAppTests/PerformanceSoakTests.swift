import AppKit
import Combine
import Darwin
import Foundation
import HPCCore
import SwiftUI
import Testing
@testable import AIREMonitorApp

// MARK: - Soak benchmark (opt-in)
//
// `HPC_PERF_SOAK=1 Tests/AIREMonitorAppTests/run_tests.sh --filter PerformanceSoak`
// drives the real coordinator and sessions through many 10 s refreshes of
// both clusters with snapshots as large as the real ones (about 100 nodes,
// 25 jobs, 10 partitions, decoded from JSON every refresh as the app does),
// on top of a day of history on disk, and prints what each refresh costs
// the process: CPU, memory, bytes written, wakeups and change
// notifications. Phases: launch, window closed, window open on the
// Overview, window open on a cluster's Capacity tab. Nothing here touches the
// network, ~/.ssh or the Keychain: the backend is a fake that decodes
// canned JSON, and the files go to a temporary project root.
//
// `HPC_PERF_SOAK_CYCLES` sets the refreshes per phase (default 180, half
// an hour of both clusters).

enum PerformanceSoak {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["HPC_PERF_SOAK"] == "1"
    }

    static var cycles: Int {
        ProcessInfo.processInfo.environment["HPC_PERF_SOAK_CYCLES"].flatMap(Int.init) ?? 180
    }
}

/// What the process has used so far (`getrusage`, `task_info`,
/// `malloc_zone_statistics`, `proc_pid_rusage`).
struct ProcessFigures {
    var cpu: TimeInterval
    /// The main thread's CPU time: what rendering and the model cost the UI.
    var mainCPU: TimeInterval
    var footprint: UInt64
    var footprintPeak: UInt64
    var mallocInUse: Int
    var logicalWrites: UInt64
    var diskWrites: UInt64
    var wakeups: UInt64

    static func now() -> ProcessFigures {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = TimeInterval(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + TimeInterval(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        var resources = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &resources) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return ProcessFigures(
            cpu: cpu,
            mainCPU: mainThreadCPU(),
            footprint: info.phys_footprint,
            footprintPeak: UInt64(clamping: info.ledger_phys_footprint_peak),
            mallocInUse: Int(stats.size_in_use),
            logicalWrites: resources.ri_logical_writes,
            diskWrites: resources.ri_diskio_byteswritten,
            wakeups: resources.ri_pkg_idle_wkups + resources.ri_interrupt_wkups
        )
    }
}

extension ProcessFigures {
    /// The main thread's port: taken on first use, which is on the main
    /// thread (the soak runs on the main actor and reads its figures first).
    private static let mainThread: mach_port_t = {
        precondition(Thread.isMainThread, "first read off the main thread")
        return mach_thread_self()
    }()

    /// The main thread's user and system time (`thread_info`).
    static func mainThreadCPU() -> TimeInterval {
        let thread = mainThread
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return 0
        }
        return TimeInterval(info.user_time.seconds + info.system_time.seconds)
            + TimeInterval(info.user_time.microseconds + info.system_time.microseconds) / 1e6
    }
}

/// What a refresh brings: snapshots that change as the real ones do, the
/// same snapshot again (only its times move), or the same snapshot with
/// one job's elapsed time moved on.
enum SoakContent: Sendable {
    case changing
    case identical
    case oneJob
}

/// Snapshots as large as the real clusters' and changing the way theirs
/// do: every refresh the time and the jobs' elapsed times; every 30th a job
/// ends and another starts; nodes' loads drift. Built once as 60 templates
/// per cluster, so making one costs the benchmark next to nothing: what is
/// measured is the app decoding and handling it.
struct SoakSnapshots: @unchecked Sendable {
    static let nodeCount = 100
    static let jobCount = 25
    static let partitionCount = 10
    static let variants = 60
    private static let collectedToken = "__COLLECTED_AT__"
    private static let startedToken = "__STARTED_AT__"
    private let templates: [ClusterID: [String]]

    init() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/collector_snapshot.json")
        let base = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var templates: [ClusterID: [String]] = [:]
        for cluster in [ClusterID.aire, .calder] {
            templates[cluster] = try (0..<Self.variants).map { index in
                try Self.template(base: base, cluster: cluster, index: index)
            }
        }
        self.templates = templates
    }

    private static func template(base: [String: Any], cluster: ClusterID, index: Int) throws -> String {
        var json = base
        json["cluster"] = ["id": cluster.rawValue, "name": cluster == .aire ? "AIRE" : "Calder"]
        json["collected_at"] = collectedToken
        json["started_at"] = startedToken
        let nodes = try #require(base["nodes"] as? [[String: Any]])
        json["nodes"] = (0..<nodeCount).map { number -> [String: Any] in
            var node = nodes[number % nodes.count]
            node["node"] = String(format: "\(cluster.rawValue)-node-%03d", number)
            node["cpu_load"] = Double((number * 7 + index) % 128)
            return node
        }
        let jobs = try #require(base["jobs"] as? [[String: Any]])
        let generation = index / 30
        json["jobs"] = (0..<jobCount).map { number -> [String: Any] in
            var job = jobs[number % jobs.count]
            job["job_id"] = String(40_000 + number + (number == 0 ? generation * 100 : 0))
            let seconds = 3600 + index * 10 + number * 60
            job["elapsed"] = String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            return job
        }
        let partitions = try #require(base["partitions"] as? [[String: Any]])
        json["partitions"] = (0..<partitionCount).map { number -> [String: Any] in
            var partition = partitions[number % partitions.count]
            partition["partition"] = "part\(number)"
            return partition
        }
        return try #require(String(data: JSONSerialization.data(withJSONObject: json), encoding: .utf8))
    }

    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func stamp(_ date: Date) -> String {
        formatter.string(from: date)
    }

    func data(cluster: ClusterID, at date: Date, index: Int) throws -> Data {
        let template = try #require(templates[cluster])[index % Self.variants]
        return Data(template
            .replacingOccurrences(of: Self.collectedToken, with: Self.stamp(date))
            .replacingOccurrences(of: Self.startedToken, with: Self.stamp(date.addingTimeInterval(-1)))
            .utf8)
    }

    /// The first template with only job 3's elapsed time moved on by
    /// `step` minutes: one row's figure changes, nothing else.
    func oneJobData(cluster: ClusterID, at date: Date, step: Int) throws -> Data {
        let data = try self.data(cluster: cluster, at: date, index: 0)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var jobs = try #require(json["jobs"] as? [[String: Any]])
        let seconds = 7200 + step * 60
        jobs[3]["elapsed"] = String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        json["jobs"] = jobs
        return try JSONSerialization.data(withJSONObject: json)
    }

    /// A day of history, as a long-running install keeps: the last hour
    /// every 10 s, one point a minute before that.
    static func seedHistory(root: TemporaryProjectRoot, cluster: ClusterID, end: Date) throws {
        var lines: [String] = []
        let encoder = JSONEncoder()
        var times: [Date] = []
        for minute in stride(from: 24 * 60, to: 60, by: -1) {
            times.append(end.addingTimeInterval(-Double(minute) * 60))
        }
        for step in stride(from: 360, to: 0, by: -1) {
            times.append(end.addingTimeInterval(-Double(step) * 10))
        }
        for (index, time) in times.enumerated() {
            let point = TrendPoint(
                collectedAt: stamp(time), totalJobs: 25 + index % 5, runningJobs: 20, pendingJobs: 5,
                gpuTotal: 64, gpuAllocated: 40 + index % 20, gpuIdle: 24 - index % 20, unavailableGpuNodes: 1,
                homeUsedPercent: 68, scratchUsedPercent: 40, homeAvailableGB: 20, scratchAvailableGB: 900,
                flashUsedPercent: nil, flashAvailableGB: nil, gpuUnknown: 0
            )
            lines.append(try #require(String(data: encoder.encode(point), encoding: .utf8)))
        }
        try root.write(lines.joined(separator: "\n") + "\n", to: ".runtime/clusters/\(cluster.rawValue)/snapshot_history.jsonl")
    }
}

/// The fake backend, except that every collection decodes a fresh JSON
/// snapshot, as `MonitorService.collectSnapshot` does with the collector's
/// output.
final class SoakBackend: ClusterBackend, @unchecked Sendable {
    let fake: FakeBackend
    private let cluster: ClusterID
    private let snapshots: SoakSnapshots
    private let clock: TestClock
    private let lock = NSLock()
    private var index = 0
    private var mode: SoakContent = .changing
    private(set) var collections = 0

    /// What the following refreshes bring.
    var content: SoakContent {
        get { lock.withLock { mode } }
        set { lock.withLock { mode = newValue } }
    }

    init(cluster: ClusterID, snapshots: SoakSnapshots, clock: TestClock) {
        self.cluster = cluster
        self.snapshots = snapshots
        self.clock = clock
        fake = FakeBackend(snapshot: makeSnapshot(cluster: cluster))
    }

    var completed: Int {
        lock.withLock { collections }
    }

    func collectSnapshot(settings: ConnectionSettings, skipStorage: Bool, jobUsage: Bool, scheduling: [SchedulingQuery]) async throws -> ClusterSnapshot {
        let (number, content) = lock.withLock { () -> (Int, SoakContent) in
            index += 1
            return (index, mode)
        }
        let data: Data
        switch content {
        case .changing:
            data = try snapshots.data(cluster: cluster, at: clock.now, index: number)
        case .identical:
            data = try snapshots.data(cluster: cluster, at: clock.now, index: 0)
        case .oneJob:
            data = try snapshots.oneJobData(cluster: cluster, at: clock.now, step: number)
        }
        let snapshot = try JSONDecoder().decode(ClusterSnapshot.self, from: data)
        lock.withLock { collections += 1 }
        return snapshot
    }

    func login(
        settings: ConnectionSettings,
        password: String,
        forceReplace: Bool,
        renewJumpHost: Bool,
        keepLiveMasters: Bool,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws -> LoginResult {
        try await fake.login(settings: settings, password: password, forceReplace: forceReplace, renewJumpHost: renewJumpHost, keepLiveMasters: keepLiveMasters, onStatus: onStatus)
    }

    func runRemoteCommand(settings: ConnectionSettings, command: String, timeout: TimeInterval) async throws -> ProcessResult {
        try await fake.runRemoteCommand(settings: settings, command: command, timeout: timeout)
    }

    func stopMaster(settings: ConnectionSettings, stopJumpIfUnused: Bool) async throws -> StopMasterReport {
        try await fake.stopMaster(settings: settings, stopJumpIfUnused: stopJumpIfUnused)
    }

    func adoptMaster(settings: ConnectionSettings) async -> MasterAdoption {
        await fake.adoptMaster(settings: settings)
    }

    func masterState(settings: ConnectionSettings) async -> MasterState {
        .answers
    }

    func masterPID(settings: ConnectionSettings) async -> pid_t? {
        nil
    }
}

/// The status item's work after every burst of changes
/// (`StatusBarMonitorController.updateStatusItem`: one digest and summary
/// per burst), without putting an item in the menu bar.
@MainActor
final class MenuBarEmulation {
    var builds = 0
    private var scheduled = false
    private var cancellable: AnyCancellable?

    init(model: AppModel) {
        let changes = [model.objectWillChange.map { _ in () }.eraseToAnyPublisher()]
            + model.sessions.map { $0.objectWillChange.map { _ in () }.eraseToAnyPublisher() }
        cancellable = Publishers.MergeMany(changes)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak model] in
                MainActor.assumeIsolated {
                    guard let self, !self.scheduled else {
                        return
                    }
                    self.scheduled = true
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.scheduled = false
                            guard let model else {
                                return
                            }
                            let digest = MenuBarDigest(model: model)
                            _ = StatusBarSummary(digest: digest, mode: model.menuBarTitleMode).signature
                            self.builds += 1
                        }
                    }
                }
            }
    }
}

@MainActor
@Suite("Performance soak (opt-in)", .serialized, .enabled(if: PerformanceSoak.isEnabled))
struct PerformanceSoakTests {
    final class Counter {
        var model = 0
        var sessions = 0
        var digests = 0
    }

    @Test("Refreshes of both clusters: launch, window closed, Overview, Jobs and Capacity open")
    func soak() async throws {
        let cycles = PerformanceSoak.cycles
        let root = try TemporaryProjectRoot()
        defer { root.remove() }
        try root.write("# collector stub\n", to: MonitorService.collectorScript)
        let start = Date(timeIntervalSince1970: 1_796_000_000)
        let snapshots = try SoakSnapshots()
        for id in [ClusterID.aire, .calder] {
            try SoakSnapshots.seedHistory(root: root, cluster: id, end: start)
        }
        let clock = TestClock(start)
        var schedulers: [ClusterID: ManualScheduler] = [:]
        var backends: [ClusterID: SoakBackend] = [:]
        var sessions: [ClusterSession] = []
        for id in [ClusterID.aire, .calder] {
            let backend = SoakBackend(cluster: id, snapshots: snapshots, clock: clock)
            let scheduler = ManualScheduler()
            backends[id] = backend
            schedulers[id] = scheduler
            sessions.append(ClusterSession(
                profile: catalogProfile(id),
                isEnabled: true,
                hostname: nil,
                backend: backend,
                scheduler: scheduler,
                terminals: makeTestTerminalManager(),
                files: FileBrowserModel(),
                now: { clock.now }
            ))
        }
        let suite = TestDefaultsSuite.makeName()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { TestDefaultsSuite.remove(suite) }
        var preferences = AppPreferences()
        preferences.username = testUsername
        let channel = root.url.appendingPathComponent("app-state", isDirectory: true)
        try FileManager.default.createDirectory(at: channel, withIntermediateDirectories: true)
        let launchStart = ProcessFigures.now()
        let model = AppModel(
            sessions: sessions,
            preferences: preferences,
            projectRoot: root.path,
            defaults: defaults,
            credentials: FakeCredentialStore(items: [:]),
            notificationService: JobNotificationService(poster: FakeNotificationPoster(), now: { clock.now }),
            sharingService: RecordingSharing(),
            autoConnectState: AutoConnectState(),
            clock: { clock.now },
            isUserPresent: { true },
            hardwareIdleSeconds: { 0 },
            calendar: { Calendar.current },
            appStateDirectory: channel,
            uptime: { clock.now.timeIntervalSince1970 }
        )
        defer { model.prepareForTermination() }
        let menuBar = MenuBarEmulation(model: model)
        model.start()
        try await waitUntil("startup probes") { model.sessions.allSatisfy { $0.hasCompletedFirstProbe && $0.isLoggedIn } }
        await settle()
        var lines = ["cycles per phase: \(cycles) (each refreshes AIRE and Calder once, 10 s apart on the test clock)"]
        lines.append(Self.describe("launch", from: launchStart, to: .now(), cycles: 1, counter: nil))

        let counter = Counter()
        var sinks: [AnyCancellable] = [model.objectWillChange.sink { _ in counter.model += 1 }]
        for session in sessions {
            sinks.append(session.objectWillChange.sink { _ in counter.sessions += 1 })
        }
        defer { sinks.removeAll() }

        let diagnoseFiles = ProcessInfo.processInfo.environment["HPC_PERF_SOAK_FILES"] == "1"
        let diagnoseFootprint = ProcessInfo.processInfo.environment["HPC_PERF_SOAK_FOOTPRINT"] == "1"
        var rewrites: [String: (count: Int, bytes: Int)] = [:]

        // `HPC_PERF_SOAK_SAMPLE_PHASE=<phase name>` with
        // `HPC_PERF_SOAK_SAMPLE=<file>`: sample that phase instead (5 s).
        let samplePhase = ProcessInfo.processInfo.environment["HPC_PERF_SOAK_SAMPLE_PHASE"]
        func runPhase(_ name: String, rendering: Bool, content: SoakContent = .changing) async throws {
            for backend in backends.values {
                backend.content = content
            }
            // One refresh to reach the content, not counted.
            if content != .changing {
                clock.advance(10)
                let counts = backends.mapValues(\.completed)
                for scheduler in schedulers.values {
                    scheduler.fire()
                }
                try await waitUntil("settling refresh") {
                    backends.allSatisfy { $0.value.completed > counts[$0.key, default: 0] }
                        && sessions.allSatisfy { !$0.refreshInFlight }
                }
                await settle(4)
                Self.spinRunLoop(0.05)
            }
            RenderCounter.reset()
            var phaseSampler: Process?
            if name == samplePhase, let file = ProcessInfo.processInfo.environment["HPC_PERF_SOAK_SAMPLE"] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                process.arguments = [String(getpid()), "5", "-mayDie", "-file", file]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                phaseSampler = process
            }
            defer { phaseSampler?.waitUntilExit() }
            counter.model = 0
            counter.sessions = 0
            let digestsBefore = menuBar.builds
            let before = ProcessFigures.now()
            for _ in 0..<cycles {
                clock.advance(10)
                let counts = backends.mapValues(\.completed)
                let filesBefore = diagnoseFiles ? Self.files(under: root.url) : [:]
                for scheduler in schedulers.values {
                    scheduler.fire()
                }
                try await waitUntil("both refreshes") {
                    backends.allSatisfy { $0.value.completed > counts[$0.key, default: 0] }
                        && sessions.allSatisfy { !$0.refreshInFlight }
                }
                await settle(4)
                if rendering {
                    Self.spinRunLoop(0.01)
                }
                if diagnoseFiles {
                    for (path, stamp) in Self.files(under: root.url) where filesBefore[path] != stamp {
                        let name = path.replacingOccurrences(of: root.url.path, with: "")
                        let entry = rewrites[name] ?? (0, 0)
                        rewrites[name] = (entry.count + 1, entry.bytes + stamp.size)
                    }
                }
            }
            counter.digests = menuBar.builds - digestsBefore
            lines.append(Self.describe(name, from: before, to: .now(), cycles: cycles, counter: counter))
            if diagnoseFiles {
                for (file, entry) in rewrites.sorted(by: { $0.value.bytes > $1.value.bytes }) {
                    lines.append(String(format: "  rewrote %@ %d times, %.1f KB/cycle", file, entry.count, Double(entry.bytes) / 1024 / Double(cycles)))
                }
                rewrites = [:]
            }
            if diagnoseFootprint {
                lines.append(Self.footprintSummary())
            }
        }

        // `HPC_PERF_SOAK_SAMPLE=<file>`: `sample` this process during the
        // window-closed phase (5 s), for where its time goes.
        var sampler: Process?
        if samplePhase == nil, let file = ProcessInfo.processInfo.environment["HPC_PERF_SOAK_SAMPLE"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            process.arguments = [String(getpid()), "5", "-mayDie", "-file", file]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            sampler = process
        }
        try await runPhase("window closed", rendering: false)
        sampler?.waitUntilExit()

        // As the app hosts it: the dashboard behind its render gate, which
        // closing the window shuts (`DashboardWindowPresenter`).
        let gate = DashboardRenderGate()
        let hosted = LayoutHost.host(DashboardRootView(gate: gate, model: model), size: CGSize(width: 1280, height: 860), settle: 0.5)
        defer { hosted.window.orderOut(nil) }
        model.selection = .overview
        try await runPhase("window open: Overview", rendering: true)
        try await runPhase("window open: Overview, identical snapshots", rendering: true, content: .identical)
        model.selection = .cluster(.aire)
        sessions[0].dashboard.selectedTab = .jobs
        Self.spinRunLoop(0.3)
        try await runPhase("window open: AIRE Jobs", rendering: true)
        try await runPhase("window open: AIRE Jobs, identical snapshots", rendering: true, content: .identical)
        try await runPhase("window open: AIRE Jobs, one job changing", rendering: true, content: .oneJob)
        // `HPC_PERF_SOAK_TABS=storage,files` adds a phase per tab.
        let extraTabs = (ProcessInfo.processInfo.environment["HPC_PERF_SOAK_TABS"] ?? "")
            .split(separator: ",").compactMap { DashboardTab(rawValue: String($0)) }
        for tab in extraTabs {
            sessions[0].dashboard.selectedTab = tab
            Self.spinRunLoop(0.3)
            try await runPhase("window open: AIRE \(tab.title)", rendering: true)
        }
        sessions[0].dashboard.selectedTab = .capacity
        Self.spinRunLoop(0.3)
        try await runPhase("window open: AIRE Capacity", rendering: true)
        try await runPhase("window open: AIRE Capacity, identical snapshots", rendering: true, content: .identical)
        lines.append(try Self.openPages(model: model, session: sessions[0]))
        gate.isRendering = false
        hosted.window.orderOut(nil)
        Self.spinRunLoop(0.3)
        try await runPhase("window closed again", rendering: false)

        let report = lines.joined(separator: "\n")
        print("PERF-SOAK\n" + report + "\nPERF-SOAK-END")
        if let path = ProcessInfo.processInfo.environment["HPC_PERF_SOAK_REPORT"] {
            try report.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    struct FileStamp: Equatable {
        let modified: Date
        let size: Int
        let inode: UInt64
    }

    /// Every file under `url` with its modification time, size and inode
    /// (an atomic rewrite changes the inode).
    static func files(under url: URL) -> [String: FileStamp] {
        var stamps: [String: FileStamp] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else {
            return stamps
        }
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else {
                continue
            }
            var info = stat()
            stat(file.path, &info)
            stamps[file.path] = FileStamp(modified: values.contentModificationDate ?? .distantPast, size: values.fileSize ?? 0, inode: info.st_ino)
        }
        return stamps
    }

    /// `footprint` of this process: its largest categories.
    static func footprintSummary() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/footprint")
        process.arguments = [String(getpid())]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else {
            return "  (footprint unavailable)"
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: "\n").prefix(14).map { "  | " + $0 }.joined(separator: "\n")
    }

    /// Lets SwiftUI and AppKit render: their updates run from the main run
    /// loop, which an async test does not turn by itself.
    /// What opening each page costs: the main thread's time and the bodies
    /// it evaluates, from the tab switch until the run loop is quiet,
    /// averaged over ten openings of each.
    @MainActor
    static func openPages(model: AppModel, session: ClusterSession) throws -> String {
        var parts: [String] = []
        let pages: [(String, () -> Void)] = [
            ("Overview", { model.selection = .overview }),
            ("Jobs", { model.selection = .cluster(session.id); session.dashboard.selectedTab = .jobs }),
            ("Capacity", { model.selection = .cluster(session.id); session.dashboard.selectedTab = .capacity }),
            ("Storage", { model.selection = .cluster(session.id); session.dashboard.selectedTab = .storage })
        ]
        for (name, open) in pages {
            var main: TimeInterval = 0
            var bodies = 0
            for _ in 0..<10 {
                // From another page each time.
                model.selection = .cluster(session.id)
                session.dashboard.selectedTab = .terminal
                spinRunLoop(0.2)
                RenderCounter.reset()
                let before = ProcessFigures.mainThreadCPU()
                open()
                spinRunLoop(0.3)
                main += ProcessFigures.mainThreadCPU() - before
                bodies += RenderCounter.all.values.reduce(0, +)
            }
            parts.append(String(format: "%@ %.1f ms, %.0f bodies", name, main * 100, Double(bodies) / 10))
        }
        return "opening a page (main thread, counted bodies; mean of 10): " + parts.joined(separator: "; ")
    }

    static func spinRunLoop(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    static func describe(_ name: String, from before: ProcessFigures, to after: ProcessFigures, cycles: Int, counter: Counter?) -> String {
        let perCycle = Double(max(cycles, 1))
        func mb(_ bytes: Double) -> String { String(format: "%.1f MB", bytes / 1_048_576) }
        var parts = [
            String(format: "cpu %.2f ms/cycle", (after.cpu - before.cpu) * 1000 / perCycle),
            String(format: "main thread %.2f ms/cycle", (after.mainCPU - before.mainCPU) * 1000 / perCycle),
            String(format: "written %.1f KB/cycle (logical), %.1f KB/cycle (disk)", Double(after.logicalWrites &- before.logicalWrites) / 1024 / perCycle, Double(after.diskWrites &- before.diskWrites) / 1024 / perCycle),
            String(format: "wakeups %.1f/cycle", Double(after.wakeups &- before.wakeups) / perCycle),
            "malloc in use \(mb(Double(before.mallocInUse))) -> \(mb(Double(after.mallocInUse)))",
            "footprint \(mb(Double(before.footprint))) -> \(mb(Double(after.footprint))), peak \(mb(Double(after.footprintPeak)))"
        ]
        if let counter {
            parts.append(String(format: "objectWillChange %.1f model + %.1f sessions per cycle; menu bar digests %.1f/cycle", Double(counter.model) / perCycle, Double(counter.sessions) / perCycle, Double(counter.digests) / perCycle))
        }
        let bodies = RenderCounter.all.filter { $0.value > 0 }.sorted { $0.key < $1.key }
        if !bodies.isEmpty {
            parts.append("bodies per cycle: " + bodies.map { String(format: "%@ %.1f", $0.key, Double($0.value) / perCycle) }.joined(separator: ", "))
        }
        return "\(name): " + parts.joined(separator: "; ")
    }
}
