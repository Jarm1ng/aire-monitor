import HPCCore
import Foundation
import os

// ISO8601DateFormatter is documented as thread-safe; share one instance
// instead of allocating a formatter per call.
nonisolated(unsafe) private let iso8601Formatter = ISO8601DateFormatter()

struct TrendPoint: Codable, Identifiable, Equatable, Sendable {
    let collectedAt: String
    let totalJobs: Int
    let runningJobs: Int
    let pendingJobs: Int
    let gpuTotal: Int
    let gpuAllocated: Int
    let gpuIdle: Int
    let unavailableGpuNodes: Int
    let homeUsedPercent: Double?
    let scratchUsedPercent: Double?
    let homeAvailableGB: Double?
    let scratchAvailableGB: Double?
    // Optional so history files written before flash was collected decode.
    let flashUsedPercent: Double?
    let flashAvailableGB: Double?
    /// GPUs whose allocation was unknown at this point (node_details failed
    /// or was cut). They are in `gpuTotal` but neither allocated nor idle,
    /// so a point with unknown GPUs must not be drawn as a utilisation
    /// figure. nil in history written before this field existed.
    var gpuUnknown: Int? = nil
    /// Startable idle GPUs per model ("H200": 4), for each pool's own
    /// history (the toolbar's GPU chips). Only models whose allocation was
    /// known: a missing model is a gap, never a dip. nil in history written
    /// before it was recorded, and on a cluster without GPUs.
    var gpuIdleByModel: [String: Int]? = nil
    /// Held jobs (array tasks one by one), which `pendingJobs` counts too:
    /// kept apart from this build on, so a later chart can separate them.
    /// nil in history written before.
    var heldJobs: Int? = nil

    var id: String { collectedAt }
}

/// Reads and writes one file atomically, quarantining files that no longer
/// decode instead of silently discarding (and later overwriting) them.
private enum JSONFile {
    static func decodeQuarantining<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            Log.cache.error(
                "Failed to decode \(url.lastPathComponent, privacy: .public); moving corrupt file aside: \(String(describing: error), privacy: .public)"
            )
            let quarantineURL = url.appendingPathExtension("bad")
            try? FileManager.default.removeItem(at: quarantineURL)
            try? FileManager.default.moveItem(at: url, to: quarantineURL)
            return nil
        }
    }

    /// `pretty` only for small files a person may read or edit
    /// (preferences, collector invocation, the widget lease). Machine-only
    /// files are written compactly: the snapshot is rewritten every refresh.
    static func write<T: Encodable>(_ value: T, to url: URL, pretty: Bool = false) throws {
        let data = try (pretty ? JSONEncoder.prettySorted : JSONEncoder.compact).encode(value)
        try writeData(data, to: url)
    }

    /// Any directory it has to create (`.runtime` first of all) is 0700.
    static func writeData(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try data.write(to: url, options: .atomic)
    }

    /// Like `writeData`, but the file is created with `mode` from the start
    /// (a temporary file opened with it, then renamed over the old one), so
    /// it is never readable by others, not even for a moment.
    static func writeData(_ data: Data, to url: URL, mode: mode_t) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var failure: Int32 = 0
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count, let base = buffer.baseAddress {
                let written = Darwin.write(descriptor, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    failure = errno
                    return
                }
                offset += written
            }
        }
        if failure == 0, fsync(descriptor) != 0 {
            failure = errno
        }
        if close(descriptor) != 0, failure == 0 {
            failure = errno
        }
        if failure == 0, rename(temporary.path, url.path) != 0 {
            failure = errno
        }
        if failure != 0 {
            unlink(temporary.path)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }
}

/// Per-cluster cache under `.runtime/clusters/<id>/`. Every cluster has its
/// own snapshot, history and job-state baseline: Slurm job ids are only
/// unique within one cluster, so a shared baseline would mis-fire
/// start/end notifications across clusters.
///
/// All methods are synchronous file operations. The running app calls the
/// writers only through `ClusterCacheWriter` (a serial background queue),
/// never on the main actor during a refresh.
struct SnapshotCache: Sendable {
    /// Lines the append-only history log may hold beyond the points
    /// `HistoryRetention` keeps before it is rewritten: about one rewrite
    /// an hour at the 10 s cadence.
    static let historyCompactionSlack = 360

    let projectRoot: String
    let clusterID: ClusterID

    static func clustersRoot(projectRoot: String) -> URL {
        URL(fileURLWithPath: projectRoot)
            .appendingPathComponent(".runtime")
            .appendingPathComponent("clusters")
    }

    var directoryURL: URL {
        Self.clustersRoot(projectRoot: projectRoot).appendingPathComponent(clusterID.rawValue)
    }

    var latestSnapshotURL: URL {
        directoryURL.appendingPathComponent("latest_snapshot.json")
    }

    var appStateURL: URL {
        directoryURL.appendingPathComponent(ClusterAppState.fileName)
    }

    /// Append-only history: one compact TrendPoint per line.
    var historyLogURL: URL {
        directoryURL.appendingPathComponent("snapshot_history.jsonl")
    }

    /// The pre-jsonl history (one pretty-printed array rewritten on every
    /// refresh). Read once and migrated into the log by the first rewrite.
    var legacyHistoryURL: URL {
        directoryURL.appendingPathComponent("snapshot_history.json")
    }

    private var jobStateURL: URL {
        directoryURL.appendingPathComponent("job_state.json")
    }

    private var collectorURL: URL {
        directoryURL.appendingPathComponent("collector.json")
    }

    // MARK: Snapshot

    func loadLatestSnapshot() -> ClusterSnapshot? {
        JSONFile.decodeQuarantining(ClusterSnapshot.self, from: latestSnapshotURL)
    }

    /// Rewritten after every refresh, even when only `collected_at` moved:
    /// the desktop widget shows this file and dates it by its contents.
    func saveLatestSnapshot(_ snapshot: ClusterSnapshot) throws {
        try JSONFile.write(snapshot, to: latestSnapshotURL)
    }

    // MARK: History

    struct HistoryLog: Equatable {
        /// Deduplicated by collection time, oldest first, as
        /// `HistoryRetention` keeps them.
        var points: [TrendPoint]
        /// Lines currently in the jsonl log (what a rewrite would shrink).
        var lineCount: Int
        /// The legacy JSON array exists, or the log holds malformed lines or
        /// more than `historyCompactionSlack` lines retention dropped: the
        /// next write should be a rewrite.
        var needsCompaction: Bool
    }

    func loadHistoryLog() -> HistoryLog {
        let fileManager = FileManager.default
        var points: [TrendPoint] = []
        let hasLegacy = fileManager.fileExists(atPath: legacyHistoryURL.path)
        if hasLegacy {
            points = JSONFile.decodeQuarantining([TrendPoint].self, from: legacyHistoryURL) ?? []
        }
        var lineCount = 0
        var malformed = 0
        if let data = try? Data(contentsOf: historyLogURL) {
            let decoder = JSONDecoder()
            for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
                lineCount += 1
                // A torn last line (crash mid-append) or a hand edit costs
                // one point, never the whole history.
                if let point = try? decoder.decode(TrendPoint.self, from: Data(line)) {
                    points.append(point)
                } else {
                    malformed += 1
                }
            }
        }
        if malformed > 0 {
            Log.cache.error(
                "Skipped \(malformed, privacy: .public) malformed line(s) in \(clusterID.rawValue, privacy: .public)/snapshot_history.jsonl"
            )
        }
        // Dedupe by membership, not just the last entry: a stale collectedAt
        // can reappear non-adjacently after an error gap, and TrendPoint.id
        // is collectedAt, so duplicates would break SwiftUI identity.
        var seen = Set<String>()
        points = HistoryRetention.retained(points.filter { seen.insert($0.collectedAt).inserted })
        return HistoryLog(
            points: points,
            lineCount: lineCount,
            needsCompaction: hasLegacy || malformed > 0 || lineCount > points.count + Self.historyCompactionSlack
        )
    }

    func loadHistory() -> [TrendPoint] {
        loadHistoryLog().points
    }

    /// Appends points as lines, in one write: where the old format re-read,
    /// re-encoded and atomically rewrote ~600 KB every 10 s. Every write
    /// costs a disk page (16 KB) however short, so the session hands over a
    /// minute of points at a time (`ClusterSession.flushHistory`).
    func appendHistory(_ points: [TrendPoint]) throws {
        guard !points.isEmpty else {
            return
        }
        var lines = Data()
        for point in points {
            lines.append(try JSONEncoder.compact.encode(point))
            lines.append(UInt8(ascii: "\n"))
        }
        guard FileManager.default.fileExists(atPath: historyLogURL.path) else {
            try JSONFile.writeData(lines, to: historyLogURL)
            return
        }
        let handle = try FileHandle(forWritingTo: historyLogURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: lines)
    }

    /// Replaces the log with exactly `points` (atomically) and completes a
    /// migration from the legacy JSON array.
    func rewriteHistory(_ points: [TrendPoint]) throws {
        let encoder = JSONEncoder.compact
        var data = Data()
        for point in points {
            data.append(try encoder.encode(point))
            data.append(UInt8(ascii: "\n"))
        }
        try JSONFile.writeData(data, to: historyLogURL)
        if FileManager.default.fileExists(atPath: legacyHistoryURL.path) {
            try FileManager.default.removeItem(at: legacyHistoryURL)
        }
    }

    // MARK: Job states

    func loadJobStateSnapshot() -> JobStateSnapshot? {
        JSONFile.decodeQuarantining(JobStateSnapshot.self, from: jobStateURL)
    }

    func saveJobStates(_ baseline: JobStateSnapshot) throws {
        try JSONFile.write(baseline, to: jobStateURL)
    }

    func saveJobStates(from jobs: [Job]) throws {
        try saveJobStates(JobStateSnapshot(jobs: jobs, observedAt: iso8601Formatter.string(from: Date())))
    }

    // MARK: App state (widget lease)

    func saveAppState(_ state: ClusterAppState) throws {
        try JSONFile.write(state, to: appStateURL, pretty: true)
    }

    func removeAppState() throws {
        guard FileManager.default.fileExists(atPath: appStateURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: appStateURL)
    }

    // MARK: Collector invocation

    /// Password-free record of the exact collector invocation, consumed by
    /// the desktop widget's fallback collection.
    func saveCollectorArguments(_ arguments: [String]) throws {
        struct CollectorInvocation: Encodable {
            let updatedAt: String
            let script: String
            let arguments: [String]
        }
        try JSONFile.write(
            CollectorInvocation(
                updatedAt: iso8601Formatter.string(from: Date()),
                script: MonitorService.collectorScript,
                arguments: arguments
            ),
            to: collectorURL,
            pretty: true
        )
    }
}

// MARK: - History retention

/// Which trend points a cluster's history keeps: every point from the
/// newest hour, then the first point of each clock minute back to 24 h
/// (whole minutes), and nothing older. That fills the charts' 24 h
/// window with about
/// 1,740 points (360 + 1,380 at the 10 s cadence), where keeping every
/// point would take 8,640. Ages count back from the newest point, never
/// from the clock, so history read after a week offline still has its
/// full last hour. Memory and the compacted log hold the same points.
enum HistoryRetention {
    /// Points this close to the newest keep full resolution.
    static let fullResolutionSpan: TimeInterval = 3600
    /// Older points keep one per clock minute.
    static let thinnedSpacing: TimeInterval = 60
    /// The longest trend window; older points are dropped.
    static let maximumAge: TimeInterval = 24 * 3600
    /// Hard cap for refreshes far faster than every 10 s: the oldest
    /// points go first.
    static let capacity = 2_000
    /// New points a running session collects between retention passes
    /// (each parses every timestamp): one pass a minute at 10 s.
    static let passInterval = 6

    /// `points` (oldest first) after retention. Idempotent, and stable as
    /// history grows: a thinned minute keeps the same point until the whole
    /// minute ages out, so thinning in batches keeps what thinning on every
    /// append would. Points without a readable time are dropped: no chart
    /// can place them.
    static func retained(_ points: [TrendPoint]) -> [TrendPoint] {
        let dates = points.map(\.collectionDate)
        guard let newest = dates.compactMap({ $0 }).max() else {
            return []
        }
        let thinnedBefore = newest.addingTimeInterval(-fullResolutionSpan)
        let oldestMinute = minute(of: newest.addingTimeInterval(-maximumAge))
        var keptMinutes = Set<Int>()
        var kept: [TrendPoint] = []
        kept.reserveCapacity(min(points.count, capacity))
        for (point, date) in zip(points, dates) {
            guard let date else {
                continue
            }
            if date < thinnedBefore {
                let bucket = minute(of: date)
                guard bucket >= oldestMinute, keptMinutes.insert(bucket).inserted else {
                    continue
                }
            }
            kept.append(point)
        }
        return kept.count > capacity ? Array(kept.suffix(capacity)) : kept
    }

    private static func minute(of date: Date) -> Int {
        Int((date.timeIntervalSince1970 / thinnedSpacing).rounded(.down))
    }
}

extension TrendPoint {
    /// When the point was collected. Retention passes and chart timelines
    /// read every point's time, and ISO8601DateFormatter takes ~50 µs a
    /// stamp (~85 ms for a day of history), so the collector's own form is
    /// read by hand; anything else goes to SlurmTimestamp.parse.
    var collectionDate: Date? {
        CollectorTimestamp.parse(collectedAt) ?? SlurmTimestamp.parse(collectedAt)
    }
}

/// A strict reader for "2026-10-13T11:49:45.636173+00:00": a fraction is
/// optional, the zone ("Z" or ±HH:MM) is not. nil for anything else,
/// out-of-range fields included, so the general parser decides those.
enum CollectorTimestamp {
    static func parse(_ text: String) -> Date? {
        var text = text
        return text.withUTF8(parse(bytes:))
    }

    private static func parse(bytes: UnsafeBufferPointer<UInt8>) -> Date? {
        func number(_ start: Int, _ count: Int) -> Int? {
            guard start + count <= bytes.count else {
                return nil
            }
            var value = 0
            for byte in bytes[start..<start + count] {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else {
                    return nil
                }
                value = value * 10 + Int(byte - UInt8(ascii: "0"))
            }
            return value
        }
        guard bytes.count >= 20,
              bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"), bytes[10] == UInt8(ascii: "T"),
              bytes[13] == UInt8(ascii: ":"), bytes[16] == UInt8(ascii: ":"),
              let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
              (1...12).contains(month), (1...daysIn(month: month, year: year)).contains(day),
              hour < 24, minute < 60, second < 60 else {
            return nil
        }
        var index = 19
        var fraction = 0.0
        if bytes[index] == UInt8(ascii: ".") {
            index += 1
            var scale = 1.0
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                scale /= 10
                fraction += Double(bytes[index] - UInt8(ascii: "0")) * scale
                index += 1
            }
            guard scale < 1 else {
                return nil
            }
        }
        let offset: Int
        if index + 1 == bytes.count, bytes[index] == UInt8(ascii: "Z") {
            offset = 0
        } else if index + 6 == bytes.count,
                  bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-"),
                  bytes[index + 3] == UInt8(ascii: ":"),
                  let hours = number(index + 1, 2), let minutes = number(index + 4, 2),
                  hours < 24, minutes < 60 {
            offset = (hours * 3600 + minutes * 60) * (bytes[index] == UInt8(ascii: "-") ? -1 : 1)
        } else {
            return nil
        }
        let seconds = daysSince1970(year: year, month: month, day: day) * 86_400
            + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days from 1970-01-01 to a proleptic Gregorian date (Howard
    /// Hinnant's days_from_civil, for years 0 and later).
    private static func daysSince1970(year: Int, month: Int, day: Int) -> Int {
        let year = month <= 2 ? year - 1 : year
        let era = (year >= 0 ? year : year - 399) / 400
        let yearOfEra = year - era * 400
        let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}

// MARK: - Preferences

/// Password-free settings persisted in `.runtime/preferences.json`.
struct AppPreferences: Codable, Equatable {
    struct ClusterPreference: Codable, Equatable {
        var enabled: Bool
        var hostname: String
    }

    var username: String = ""
    var route: ConnectionRoute = .directVPN
    var jumpHostname: String = HPCDefaults.jumpHostname
    var duoOption: String = HPCDefaults.duoOption
    /// "Remember in Keychain". Persisted so an opt-out survives relaunch;
    /// files written before it existed decode as true (the old default).
    var rememberPassword: Bool = true
    /// Link the live sessions into ~/.ssh so `ssh aire` and friends ride
    /// them (see SessionSharing.swift).
    var shareSessions: Bool = true
    /// Sign a dropped session in again by itself (AutoReconnectPolicy).
    var reconnectAutomatically: Bool = true
    /// …also while nobody is at the Mac. Off by default: it sends Duo
    /// pushes unattended.
    var reconnectWhileAway: Bool = false
    /// While signing in away: no automatic sign-in in this daily window.
    var quietHours: QuietHours = .standard
    /// While signing in away: R, the wait after a first unanswered push
    /// (3R after a second), in minutes; one of `PushBudget.retryWaitChoices`.
    var retryWaitMinutes: Int = PushBudget.defaultRetryWaitMinutes
    /// Sample running jobs' GPU, CPU and memory use on their nodes.
    var sampleJobUsage: Bool = true
    /// Ask the read-only scheduling queries every 5 minutes.
    var schedulingDetails: Bool = true
    /// What the menu bar item shows next to its icon.
    var menuBarTitleMode: StatusTitleMode = .runningJobs
    /// Keyed by ClusterID.rawValue.
    var clusters: [String: ClusterPreference] = [:]
    /// "overview" or "cluster:<id>".
    var selection: String?

    enum CodingKeys: String, CodingKey {
        case username
        case route
        case jumpHostname
        case duoOption
        // Stored as "rememberInKeychain": preferences.json is password-free
        // by construction, and stays free of the word too.
        case rememberPassword = "rememberInKeychain"
        case shareSessions
        case reconnectAutomatically
        case reconnectWhileAway
        case quietHours
        case retryWaitMinutes
        case sampleJobUsage
        case schedulingDetails
        case menuBarTitleMode
        case clusters
        case selection
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        route = (try? container.decodeIfPresent(ConnectionRoute.self, forKey: .route)) ?? .directVPN
        jumpHostname = try container.decodeIfPresent(String.self, forKey: .jumpHostname) ?? HPCDefaults.jumpHostname
        duoOption = try container.decodeIfPresent(String.self, forKey: .duoOption) ?? HPCDefaults.duoOption
        rememberPassword = (try? container.decodeIfPresent(Bool.self, forKey: .rememberPassword)) ?? true
        shareSessions = (try? container.decodeIfPresent(Bool.self, forKey: .shareSessions)) ?? true
        reconnectAutomatically = (try? container.decodeIfPresent(Bool.self, forKey: .reconnectAutomatically)) ?? true
        reconnectWhileAway = (try? container.decodeIfPresent(Bool.self, forKey: .reconnectWhileAway)) ?? false
        quietHours = (try? container.decodeIfPresent(QuietHours.self, forKey: .quietHours)) ?? .standard
        retryWaitMinutes = PushBudget.validRetryWaitMinutes(
            (try? container.decodeIfPresent(Int.self, forKey: .retryWaitMinutes)) ?? PushBudget.defaultRetryWaitMinutes
        )
        sampleJobUsage = (try? container.decodeIfPresent(Bool.self, forKey: .sampleJobUsage)) ?? true
        schedulingDetails = (try? container.decodeIfPresent(Bool.self, forKey: .schedulingDetails)) ?? true
        menuBarTitleMode = (try? container.decodeIfPresent(StatusTitleMode.self, forKey: .menuBarTitleMode)) ?? .runningJobs
        clusters = try container.decodeIfPresent([String: ClusterPreference].self, forKey: .clusters) ?? [:]
        selection = try container.decodeIfPresent(String.self, forKey: .selection)
    }
}

struct PreferencesStore {
    let projectRoot: String

    private var runtimeURL: URL {
        URL(fileURLWithPath: projectRoot).appendingPathComponent(".runtime")
    }

    private var preferencesURL: URL {
        runtimeURL.appendingPathComponent("preferences.json")
    }

    /// Loads preferences, migrating a pre-multi-cluster installation on
    /// first launch: the single-cluster connection profile seeds the shared
    /// sign-in fields and AIRE's host, and the single-cluster snapshot cache
    /// files move into `.runtime/clusters/aire/` (the only cluster that
    /// existed then).
    func load() -> AppPreferences {
        migrateLegacySnapshotFiles()
        if let preferences = JSONFile.decodeQuarantining(AppPreferences.self, from: preferencesURL) {
            return preferences
        }
        return legacyPreferences() ?? AppPreferences()
    }

    func save(_ preferences: AppPreferences) throws {
        try JSONFile.write(preferences, to: preferencesURL, pretty: true)
    }

    private func legacyPreferences() -> AppPreferences? {
        struct LegacyConnectionProfile: Decodable {
            let username: String?
            let aireHostname: String?
            let useJumpHost: Bool?
            let useSSHAlias: Bool?
            let jumpHostname: String?
        }
        let url = runtimeURL.appendingPathComponent("connection_profile.json")
        guard let legacy = JSONFile.decodeQuarantining(LegacyConnectionProfile.self, from: url) else {
            return nil
        }
        var preferences = AppPreferences()
        preferences.username = legacy.username ?? ""
        preferences.route = (legacy.useSSHAlias != true && legacy.useJumpHost == true) ? .rashJump : .directVPN
        if let jump = legacy.jumpHostname, !jump.isEmpty {
            preferences.jumpHostname = jump
        }
        if let host = legacy.aireHostname, !host.isEmpty {
            preferences.clusters[ClusterID.aire.rawValue] = .init(enabled: true, hostname: host)
        }
        return preferences
    }

    private func migrateLegacySnapshotFiles() {
        let fileManager = FileManager.default
        let aireDirectory = SnapshotCache.clustersRoot(projectRoot: projectRoot)
            .appendingPathComponent(ClusterID.aire.rawValue)
        for name in ["latest_snapshot.json", "snapshot_history.json", "job_state.json"] {
            let legacy = runtimeURL.appendingPathComponent(name)
            let migrated = aireDirectory.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: legacy.path),
                  !fileManager.fileExists(atPath: migrated.path) else {
                continue
            }
            do {
                try fileManager.createDirectory(at: aireDirectory, withIntermediateDirectories: true)
                try fileManager.moveItem(at: legacy, to: migrated)
            } catch {
                Log.cache.error(
                    "Could not migrate \(name, privacy: .public) into clusters/aire: \(String(describing: error), privacy: .public)"
                )
            }
        }
    }
}

// MARK: - Automatic sign-in state

/// What automatic sign-in remembers across launches, in
/// `.runtime/auto_connect.json`: the Duo push budget, so a relaunch never
/// refills it, and which clusters the user left signed in, for the relaunch
/// rule (one signed in last time and gone at launch counts as a drop).
struct AutoConnectState: Codable, Equatable {
    /// A cluster the user wants signed in: written when a sign-in succeeds
    /// or a live session is found. Removed when the user disconnects it
    /// (before anything closes), switches it off or changes route, and
    /// when a Reconnect or Renew they asked for fails or is
    /// cancelled (the old session is gone by then; a probe that finds it
    /// alive writes it again). A drop leaves it in place.
    struct Intent: Codable, Equatable {
        var route: ConnectionRoute
        var username: String
        var signedInAt: Date
        /// When the app saw the session drop; nil while it is live.
        var droppedAt: Date?
        /// The live session's control socket. A drop counts at launch only
        /// when the cluster's socket is still this one (no host or account
        /// edit since); nil (an older file) never counts.
        var controlPath: String?
    }

    var budget = PushBudget()
    /// Keyed by ClusterID.rawValue.
    var intents: [String: Intent] = [:]
    /// Set while an automatic sign-in's helper runs, before it can send a
    /// push. Still set at launch, the app ended without seeing how it went
    /// (a crash, a force quit, power loss): that counts as a push that went
    /// unanswered.
    var automaticSignInSince: Date?
    /// The user denied the Keychain access prompt of an automatic sign-in
    /// (or the read failed outright while they were there): no automatic
    /// sign-in asks again by itself, across launches too, until a read
    /// finds the password or the user signs in.
    var keychainDenied = false
    /// When this build last ran in this checkout (refreshed every few
    /// minutes and at quit). At launch, files only the app writes that are
    /// newer than this mean another build ran since (a rollback), so the
    /// intents are stale.
    var lastRunAt: Date?
    /// Set while a sign-in asked for with `hpc-session reconnect` runs its
    /// helper, before it can push. Still set at launch (a crash, a force
    /// quit): its push counts as unanswered, and further requests wait for
    /// the user.
    var requestedSignInSince: Date?
    /// When the last `hpc-session reconnect` was accepted (its 2-minute
    /// spacing holds across launches).
    var lastRequestAcceptedAt: Date?
    /// Automatic successes of the last 5 minutes, by cluster, with the
    /// strikes each wiped (`AutoReconnectPolicy.ProvisionalSuccess`): a
    /// relaunch within the window still counts a quick drop.
    var provisionalSuccesses: [String: AutoReconnectPolicy.ProvisionalSuccess] = [:]

    init() {}

    private enum CodingKeys: String, CodingKey {
        case budget
        case intents
        case automaticSignInSince
        case keychainDenied
        case lastRunAt
        case requestedSignInSince
        case lastRequestAcceptedAt
        case provisionalSuccesses
    }

    /// The budget and the in-flight marker are strict: one that is there
    /// but does not read throws, and the store then loads the whole record
    /// as unreadable (stopped). Unreadable intents only mean "no drop at
    /// launch".
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        budget = try container.decodeIfPresent(PushBudget.self, forKey: .budget) ?? PushBudget()
        intents = (try? container.decodeIfPresent([String: Intent].self, forKey: .intents)) ?? [:]
        automaticSignInSince = try container.decodeIfPresent(Date.self, forKey: .automaticSignInSince)
        keychainDenied = try container.decodeIfPresent(Bool.self, forKey: .keychainDenied) ?? false
        lastRunAt = try? container.decodeIfPresent(Date.self, forKey: .lastRunAt)
        requestedSignInSince = try container.decodeIfPresent(Date.self, forKey: .requestedSignInSince)
        lastRequestAcceptedAt = try container.decodeIfPresent(Date.self, forKey: .lastRequestAcceptedAt)
        provisionalSuccesses = try container.decodeIfPresent([String: AutoReconnectPolicy.ProvisionalSuccess].self, forKey: .provisionalSuccesses) ?? [:]
    }

    /// How long after `lastRunAt` the app's own last writes may still land
    /// (the heartbeat is refreshed every 5 minutes).
    static let lastRunSlack: TimeInterval = 10 * 60

    /// Whether another build (an older one after a rollback) ran in this
    /// checkout since `lastRun`: a cluster's job-state baseline or history
    /// log, which only the app writes (never the widget), changed later.
    static func anotherAppRan(since lastRun: Date, projectRoot: String) -> Bool {
        let clusters = URL(fileURLWithPath: projectRoot).appendingPathComponent(".runtime/clusters")
        let limit = lastRun.addingTimeInterval(lastRunSlack)
        let manager = FileManager.default
        for directory in (try? manager.contentsOfDirectory(atPath: clusters.path)) ?? [] {
            for name in ["job_state.json", "snapshot_history.jsonl", "snapshot_history.json"] {
                let path = clusters.appendingPathComponent(directory).appendingPathComponent(name).path
                if let modified = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date, modified > limit {
                    return true
                }
            }
        }
        return false
    }

    /// What a record that exists but cannot be read loads as: stopped until
    /// the user signs in, with no intents (no drop at launch).
    static var unreadable: AutoConnectState {
        var state = AutoConnectState()
        state.budget = .unreadable
        return state
    }
}

struct AutoConnectStore {
    let url: URL

    /// The checkout's record: `.runtime/auto_connect.json`.
    init(projectRoot: String) {
        url = URL(fileURLWithPath: projectRoot).appendingPathComponent(".runtime/auto_connect.json")
    }

    /// The per-user copy of what belongs to the person rather than to a
    /// checkout (one person answers every push, whichever checkout asked):
    /// the push budget, an automatic sign-in in flight and a denied
    /// Keychain prompt, in `push_budget.json` of the app's per-user folder.
    /// Its intents stay empty; they belong to the root.
    init(userDirectory: URL) {
        url = userDirectory.appendingPathComponent("push_budget.json")
        privateFolder = userDirectory
    }

    /// The per-user folder, made 0700 before every write (whoever created
    /// it first, the instance guard of an older build say, may have used
    /// the default mode).
    private var privateFolder: URL?

    /// The two records as one: the stricter budget, either in-flight
    /// marker, either deny, and the root's intents. A checkout can only
    /// make the budget stricter, never refill it.
    static func merged(root: AutoConnectState, user: AutoConnectState) -> AutoConnectState {
        var state = root
        state.budget = PushBudget.stricter(root.budget, user.budget)
        state.automaticSignInSince = user.automaticSignInSince ?? root.automaticSignInSince
        state.keychainDenied = root.keychainDenied || user.keychainDenied
        state.requestedSignInSince = user.requestedSignInSince ?? root.requestedSignInSince
        state.lastRequestAcceptedAt = [user.lastRequestAcceptedAt, root.lastRequestAcceptedAt].compactMap { $0 }.max()
        // Either copy's, the later of two for one cluster, with the
        // stricter budget it would restore.
        for (id, success) in user.provisionalSuccesses {
            guard var known = state.provisionalSuccesses[id] else {
                state.provisionalSuccesses[id] = success
                continue
            }
            known.budgetBefore = PushBudget.stricter(known.budgetBefore, success.budgetBefore)
            if success.at > known.at {
                known.at = success.at
                known.chain = success.chain
            }
            state.provisionalSuccesses[id] = known
        }
        return state
    }

    /// Fails closed. No file: a fresh record. A file that is there but
    /// cannot be read or decoded (empty, cut short, unreadable, a budget or
    /// marker of the wrong shape): stopped until the user signs in
    /// (`AutoConnectState.unreadable`), never a refilled budget. The file
    /// is left in place, so a relaunch reads the same until a save replaces
    /// it; a copy is kept beside it as `.bad`.
    func load() -> AutoConnectState {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT {
                return AutoConnectState()
            }
            Log.cache.error("auto_connect.json cannot be looked at (errno \(errno, privacy: .public)): automatic sign-in stays stopped")
            return .unreadable
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(AutoConnectState.self, from: data)
        } catch {
            Log.cache.error("auto_connect.json cannot be read: automatic sign-in stays stopped until you sign in: \(String(describing: error), privacy: .public)")
            let copy = url.appendingPathExtension("bad")
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.copyItem(at: url, to: copy)
            return .unreadable
        }
    }

    /// Written 0600 (atomically), in a `.runtime` the app creates 0700.
    func save(_ state: AutoConnectState) throws {
        if let privateFolder {
            try PrivateFolder.prepare(privateFolder)
        }
        try JSONFile.writeData(JSONEncoder.prettySorted.encode(state), to: url, mode: 0o600)
    }
}

/// The app's per-user folder (`~/Library/Application Support/
/// LeedsHPCMonitor`): `app.lock`, the per-user record and the hpc-session
/// channel. Only the user may list or write it.
enum PrivateFolder {
    /// Creates `folder` 0700, or makes an existing one 0700.
    static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if info.st_mode & 0o777 != 0o700 {
            guard chmod(folder.path, 0o700) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}

extension TrendPoint {
    init(snapshot: ClusterSnapshot) {
        let fleet = GPUFleet(nodes: snapshot.nodes)
        let storage = snapshot.storage ?? []
        let home = storage.first { $0.kind == .home }
        let scratch = storage.first { $0.kind == .scratch }
        let flash = storage.first { $0.kind == .flash }

        collectedAt = snapshot.collectedAt
        totalJobs = snapshot.jobs.reduce(0) { $0 + $1.taskMultiplicity }
        runningJobs = snapshot.jobs.filter { $0.jobState.isRunning }.count
        pendingJobs = snapshot.jobs.filter { $0.jobState.isPending }.reduce(0) { $0 + $1.taskMultiplicity }
        gpuTotal = fleet.total
        gpuAllocated = fleet.allocated
        // Startable idle GPUs only (same rule as every other surface):
        // nothing on unavailable nodes, stranded GPUs or unknown allocation.
        gpuIdle = fleet.idle
        unavailableGpuNodes = fleet.unavailableNodes
        homeUsedPercent = home?.usedPercent
        scratchUsedPercent = scratch?.usedPercent
        homeAvailableGB = home?.availableGB
        scratchAvailableGB = scratch?.availableGB
        flashUsedPercent = flash?.usedPercent
        flashAvailableGB = flash?.availableGB
        gpuUnknown = fleet.unknown
        let known = fleet.pools.filter { $0.unknown == 0 }
        gpuIdleByModel = known.isEmpty ? nil : Dictionary(known.map { ($0.label, $0.idle) }, uniquingKeysWith: +)
        heldJobs = snapshot.jobs.filter(\.isHeld).reduce(0) { $0 + $1.taskMultiplicity }
    }
}

extension JSONEncoder {
    static let prettySorted: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    /// No whitespace, no key sorting: the cheapest encoding for files only
    /// machines read.
    static let compact: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()
}
