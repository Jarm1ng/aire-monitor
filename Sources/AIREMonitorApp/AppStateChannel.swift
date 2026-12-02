import Foundation

// MARK: - The local channel to `hpc-session`

/// The app's side of `hpc-session reconnect`, `hpc-session auto-connect`
/// and the auto-connect lines of `hpc-session status`: a status file the app
/// writes, and one request file the command writes and the app answers, in
/// the folder `app.lock` lives in (`~/Library/Application Support/
/// LeedsHPCMonitor`, 0700). Every file is 0600 and replaced atomically.
/// Nothing listens on the network; whoever can write that folder is the
/// user already.
@MainActor
final class AppStateChannel {
    /// What `hpc-session` may read: no username, host, path or socket.
    struct Status: Codable, Equatable {
        struct Cluster: Codable, Equatable {
            var live: Bool
            /// The card's next step for a dropped cluster ("Duo push not
            /// answered, next try 14:35"); nil while live.
            var next: String?
            /// The line `hpc-session status` prints for it.
            var cli: String?
        }

        var version = 1
        var pid: Int32
        var updatedEpoch: Double
        var settings: Settings
        var armed: Bool
        /// "armed", "off", or "not ready: …".
        var readiness: String
        /// The menu bar's away line ("Away sign-in on · quiet hours
        /// 00:00–08:00").
        var line: String
        var clusters: [String: Cluster]

        /// Equal apart from when it was written.
        func sameContent(as other: Status) -> Bool {
            var a = self, b = other
            a.updatedEpoch = 0
            b.updatedEpoch = 0
            return a == b
        }
    }

    /// The automatic sign-in's settings, in the preference file's keys.
    struct Settings: Codable, Equatable {
        var reconnectAutomatically: Bool
        var reconnectWhileAway: Bool
        var quietHours: QuietHours
        var retryWaitMinutes: Int
        var shareSessions: Bool
    }

    /// A change `hpc-session auto-connect` asks for: only the keys given.
    struct SettingsChange: Decodable, Equatable {
        struct Quiet: Decodable, Equatable {
            var isEnabled: Bool?
            var start: Int?
            var end: Int?
        }

        var reconnectAutomatically: Bool?
        var reconnectWhileAway: Bool?
        var quietHours: Quiet?
        var retryWaitMinutes: Int?
        var shareSessions: Bool?
    }

    struct Request: Decodable, Equatable {
        enum Kind: String, Decodable {
            case reconnect
            case settings
        }

        var id: String
        var kind: Kind
        var clusters: [String]?
        var settings: SettingsChange?
        var createdEpoch: Double?
    }

    struct Response: Encodable, Equatable {
        enum Result: String, Encodable {
            case accepted
            case alreadyUp = "already-up"
            case refused
            case nothingToDo = "nothing-to-do"
        }

        var id: String
        var result: Result
        var message: String
        var clusters: [String: String] = [:]
        var settings: Settings?
        var readiness: String?
    }

    /// A request older than this when it is read is stale (written while
    /// the app was not running, or not read in time): answered "refused",
    /// never acted on.
    static let requestLifetime: TimeInterval = 30
    /// Nothing is started for a request written longer ago than this:
    /// checked again right before a sign-in is queued, after the master
    /// checks (up to 15 s per old session). `hpc-session` waits longer than
    /// this for the answer (75 s), so it never gives up while the app may
    /// still start something.
    static let requestDeadline: TimeInterval = 60
    /// How often the status is rewritten even when nothing changed, so its
    /// time proves the app is alive.
    static let statusHeartbeat: TimeInterval = 60

    let directory: URL
    private let now: () -> Date
    /// Answers one request (the app's sign-in and settings logic).
    var onRequest: ((Request) async -> Response)?
    private var source: DispatchSourceFileSystemObject?
    private var answered: [String] = []
    private var lastStatus: Status?
    private var lastStatusWrite: Date?

    static var defaultDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["HPC_APP_STATE_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LeedsHPCMonitor", isDirectory: true)
    }

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    var statusURL: URL { directory.appendingPathComponent("auto-connect-status.json") }
    var requestURL: URL { directory.appendingPathComponent("request.json") }
    var responseURL: URL { directory.appendingPathComponent("response.json") }

    /// Creates the folder if needed, makes it 0700 (it may have been made
    /// with the default mode for `app.lock`), and watches it: the command's
    /// rename lands as a write on the folder.
    func start() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            Log.app.error("hpc-session channel unavailable: \(error.localizedDescription, privacy: .public)")
            return
        }
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else {
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.check()
            }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        self.source = source
        check()
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    /// Answers a waiting request, once. Anything unreadable, or older than
    /// `requestLifetime`, is dropped unanswered.
    func check() {
        guard let data = try? Data(contentsOf: requestURL) else {
            return
        }
        try? FileManager.default.removeItem(at: requestURL)
        guard let request = try? JSONDecoder().decode(Request.self, from: data) else {
            Log.app.info("hpc-session request ignored: unreadable")
            return
        }
        guard !answered.contains(request.id) else {
            return
        }
        answered.append(request.id)
        if answered.count > 32 {
            answered.removeFirst(answered.count - 32)
        }
        let age = now().timeIntervalSince1970 - (request.createdEpoch ?? 0)
        guard age >= -5, age < Self.requestLifetime else {
            Log.app.info("hpc-session request \(request.id, privacy: .public) refused: stale")
            answer(Response(
                id: request.id,
                result: .refused,
                message: "The request is too old (written \(Int(age)) s ago, perhaps while Leeds HPC Monitor was not running): nothing was done. Run it again."
            ))
            return
        }
        guard let onRequest else {
            return
        }
        Task { @MainActor [weak self] in
            let response = await onRequest(request)
            self?.answer(response)
        }
    }

    private func answer(_ response: Response) {
        do {
            try Self.writeAtomically(JSONEncoder.prettySortedForChannel.encode(response), to: responseURL)
        } catch {
            Log.app.error("hpc-session answer not written: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Whether a request is still young enough to start anything for
    /// (`requestDeadline`).
    func isWithinDeadline(_ request: Request) -> Bool {
        guard let created = request.createdEpoch else {
            return false
        }
        return now().timeIntervalSince1970 - created <= Self.requestDeadline
    }

    /// Writes the status when it changed, or when the heartbeat is due.
    func publish(_ status: Status) {
        let current = now()
        if let lastStatus, lastStatus.sameContent(as: status),
           let lastStatusWrite, current.timeIntervalSince(lastStatusWrite) < Self.statusHeartbeat {
            return
        }
        do {
            try Self.writeAtomically(JSONEncoder.prettySortedForChannel.encode(status), to: statusURL)
            lastStatus = status
            lastStatusWrite = current
        } catch {
            Log.app.error("hpc-session status not written: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The app is quitting: the status says so at once.
    func withdrawStatus() {
        try? FileManager.default.removeItem(at: statusURL)
    }

    /// A 0600 temporary file in the same folder, renamed over `url`.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent().path
        var template = Array("\(folder)/.tmp-XXXXXX".utf8CString)
        var tempPath = ""
        let descriptor = template.withUnsafeMutableBufferPointer { buffer -> Int32 in
            let descriptor = mkstemp(buffer.baseAddress!)
            tempPath = String(cString: buffer.baseAddress!)
            return descriptor
        }
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer {
            unlink(tempPath)
        }
        fchmod(descriptor, 0o600)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(tempPath, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

extension JSONEncoder {
    static let prettySortedForChannel: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}
