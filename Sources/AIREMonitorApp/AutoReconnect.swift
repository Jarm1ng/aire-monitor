import HPCCore
import Foundation

// MARK: - Signing dropped sessions in again
//
// "Sign in again after a drop" signs a cluster whose session ended on its
// own in again with the saved password, and the user approves the Duo push
// on their phone. Every attempt can send a push, so everything here is
// about bounding pushes. One `PushBudget`, persisted and shared by every
// cluster and both modes (one person answers every push), counts them: a
// declined push or a cancelled sign-in stops everything until the user
// signs in, and so does a push nobody answered at the Mac.
//
// - While present (the default): only while someone is at the Mac, and a
//   few tries per drop.
// - Also while away (opt-in): no presence needed, but never inside quiet
//   hours. An unanswered push delays the next one (15 min, then 45 min)
//   and a third in a row stops everything. Attempts that provably sent no
//   push (network not ready, a login node that refuses) retry on a backoff
//   for up to a day; an old session that still answers is looked at again
//   every 30 s.
//
// `AutoReconnectPolicy.mayStartAutomaticPush(for:in:)` is the one place that
// decides whether an automatic push may start (and
// `mayContinueAutomaticSignIn(of:in:)` the same rules for the next cluster
// of one already running). The policy is a pure value: time, presence, the
// network and the saved password come in a `Context`.

// MARK: - What a sign-in did about Duo

/// What one sign-in did about Duo, as far as the app can prove. The
/// helpers report it on a "HPC-DUO:" line (HPC_REPORT_DUO=1, see
/// hpc_start_target_master.zsh); without one, the exit status and the
/// progress lines decide.
enum DuoPush: String, Codable, Equatable, Sendable, CaseIterable {
    /// No push was requested: every leg reused a master, or failed before
    /// the server asked for Duo.
    case none
    /// A push was approved (the sign-in may still have failed after it).
    case approved
    /// The push was declined.
    case declined
    /// The push expired, or the wait for it ended first (the helper's
    /// deadline, or the connection was lost while waiting).
    case unanswered
    /// A push was, or may have been, requested and nothing tells how it
    /// ended. Treated like `declined`.
    case unknown
    /// Nothing proves whether a push was requested (no "HPC-DUO:" line).
    /// Counted as a push that went unanswered.
    case unproven

    /// The word a helper prints after "HPC-DUO: "; an unfamiliar word is
    /// `unknown`.
    init(reported word: String) {
        self = DuoPush(rawValue: word.trimmingCharacters(in: .whitespaces).lowercased()) ?? .unknown
    }

    /// One sign-in's result from its legs (rash, then the cluster): the
    /// most telling one wins — a refusal over a missed push, a missed push
    /// over an approval, any push over none.
    static func combined(_ legs: [DuoPush]) -> DuoPush {
        let rank: [DuoPush] = [.declined, .unknown, .unanswered, .unproven, .approved, .none]
        return rank.first { legs.contains($0) } ?? .none
    }

    /// The last "HPC-DUO:" line in a helper's stdout, if it printed one.
    static func reported(in output: String) -> DuoPush? {
        output.split(separator: "\n").reversed().lazy.compactMap { line -> DuoPush? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(Self.linePrefix) else {
                return nil
            }
            let rest = trimmed.dropFirst(Self.linePrefix.count)
            let word = rest.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            return DuoPush(reported: word)
        }.first
    }

    static let linePrefix = "HPC-DUO: "

    /// A failed helper that printed no "HPC-DUO:" line (an older script, or
    /// one the app's watchdog killed): what its exit status proves.
    /// `sawDuoPrompt` is whether its progress lines said a push was on its
    /// way.
    static func inferred(exitCode: Int32, isJumpLeg: Bool, sawDuoPrompt: Bool) -> DuoPush {
        switch exitCode {
        case 2, 3, 4:
            // Configuration, no jump master, nothing to adopt: before ssh.
            return .none
        case 5 where !isJumpLeg:
            // An existing master that does not answer, left running.
            return .none
        case 13:
            // Both legs report 13 only before any Duo prompt.
            return .none
        case 15:
            return .unknown
        case MonitorService.processTimedOutExitCode:
            return sawDuoPrompt ? .unanswered : .unproven
        default:
            return .unproven
        }
    }

    /// For a failure that carries no report at all (a fake backend in
    /// tests, or an error from before any helper ran).
    static func inferred(from error: MonitorError, sawDuoPrompt: Bool) -> DuoPush {
        switch error {
        case .passwordRejected, .existingSessionUnresponsive, .existingSessionUnchecked, .missingFile:
            return .none
        case .duoNotApproved:
            return .unknown
        case .loginTimedOut:
            return sawDuoPrompt ? .unanswered : .unproven
        default:
            return .unproven
        }
    }
}

// MARK: - Quiet hours

/// A daily stretch without automatic sign-ins: the user is asleep and
/// cannot approve Duo. Wall-clock minutes after local midnight in the Mac's
/// current time zone, so a DST day keeps the same clock times. The window
/// may cross midnight (23:30 to 07:00); equal ends mean no quiet time at
/// all.
struct QuietHours: Equatable, Codable, Sendable {
    var isEnabled: Bool
    /// Minutes after midnight, 0..<1440.
    var start: Int
    var end: Int

    static let minutesPerDay = 24 * 60
    /// 00:00 to 08:00.
    static let standard = QuietHours(isEnabled: true, start: 0, end: 8 * 60)

    init(isEnabled: Bool, start: Int, end: Int) {
        self.isEnabled = isEnabled
        self.start = Self.clamped(start)
        self.end = Self.clamped(end)
    }

    static func clamped(_ minute: Int) -> Int {
        ((minute % minutesPerDay) + minutesPerDay) % minutesPerDay
    }

    /// Whether the window has any length at all.
    var isEffective: Bool {
        isEnabled && start != end
    }

    static func minuteOfDay(_ date: Date, calendar: Calendar) -> Int {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    func contains(_ date: Date, calendar: Calendar) -> Bool {
        guard isEffective else {
            return false
        }
        let minute = Self.minuteOfDay(date, calendar: calendar)
        return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
    }

    /// When the quiet stretch around `date` ends; nil when `date` is not in
    /// one. On a DST day an end time that does not exist (skipped) becomes
    /// the next time that does, and one that happens twice ends at whichever
    /// comes first after `date`.
    func end(after date: Date, calendar: Calendar) -> Date? {
        guard contains(date, calendar: calendar) else {
            return nil
        }
        let target = DateComponents(hour: end / 60, minute: end % 60)
        return [Calendar.RepeatedTimePolicy.first, .last].compactMap {
            calendar.nextDate(after: date, matching: target, matchingPolicy: .nextTime, repeatedTimePolicy: $0, direction: .forward)
        }.min()
    }

    /// When the first quiet stretch that is under way at `from`, or begins
    /// before or at `to`, ends; nil when none touches that interval. Quiet
    /// hours begin and end on whole minutes, so every minute boundary in
    /// between is looked at: a window shorter than the interval is never
    /// stepped over.
    func end(ofStretchTouching from: Date, through to: Date, calendar: Calendar) -> Date? {
        guard isEffective else {
            return nil
        }
        if let end = end(after: from, calendar: calendar) {
            return end
        }
        var minute = calendar.dateInterval(of: .minute, for: from)?.end ?? from.addingTimeInterval(60)
        while minute <= to {
            if let end = end(after: minute, calendar: calendar) {
                return end
            }
            minute = minute.addingTimeInterval(60)
        }
        return nil
    }

    /// "00:00" for a minute of the day, in the 24-hour form Settings uses.
    static func clockText(_ minute: Int) -> String {
        String(format: "%02d:%02d", clamped(minute) / 60, clamped(minute) % 60)
    }

    /// A minute of the day as a time on a fixed winter day (no DST change),
    /// which is all a time-only picker or a clock string looks at.
    static func date(forMinute minute: Int, calendar: Calendar) -> Date {
        let minute = clamped(minute)
        let day = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        return calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day) ?? day
    }

    /// A minute of the day in the locale's own clock ("08:00", "8:00 AM").
    static func localClock(_ minute: Int, calendar: Calendar) -> String {
        ReconnectNext.clockFormatter(template: "jmm", calendar: calendar).string(from: date(forMinute: minute, calendar: calendar))
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case start
        case end
    }

    /// Lenient: a missing or odd field takes the default's value.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            isEnabled: (try? container.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? Self.standard.isEnabled,
            start: (try? container.decodeIfPresent(Int.self, forKey: .start)) ?? Self.standard.start,
            end: (try? container.decodeIfPresent(Int.self, forKey: .end)) ?? Self.standard.end
        )
    }
}

// MARK: - The push budget

/// How many automatic Duo pushes may still go out, across every cluster and
/// in either mode: one person answers them all. Persisted, so neither a
/// relaunch nor switching "Also while I'm away" on or off refills it.
struct PushBudget: Equatable, Codable, Sendable {
    enum Stop: String, Codable, Equatable, Sendable {
        /// A push was declined, or ended for no known reason.
        case declined
        /// Pushes went unanswered: `limit` in a row while away, one at the
        /// Mac.
        case unanswered
        /// The user cancelled a sign-in.
        case cancelled
        /// The saved record of earlier pushes exists but could not be read:
        /// how many went unanswered, or whether everything was stopped, is
        /// unknown, so nothing is pushed until the user signs in.
        case stateUnreadable

        /// The user's "no" (a decline, or an answer that could not be
        /// told), their cancel, or a record nobody can vouch for: only
        /// their own sign-in at the Mac lifts it, never a request.
        var onlyTheUserLifts: Bool {
            self != .unanswered
        }

        /// Which of two stops a merged record keeps: the user's "no", then
        /// their cancel, then a record nobody can vouch for, then a pause
        /// after unanswered pushes (the only one a request may pass).
        var strictness: Int {
            switch self {
            case .unanswered:
                return 0
            case .stateUnreadable:
                return 1
            case .cancelled:
                return 2
            case .declined:
                return 3
            }
        }
    }

    /// Pushes in a row that did not end in a session (the strikes).
    private(set) var unansweredInARow = 0
    /// When the last of them ended.
    private(set) var lastUnansweredAt: Date?
    /// Set: nothing more is pushed until the user signs in.
    private(set) var stop: Stop?
    /// How many of the strikes were pushes the user approved, after which
    /// the sign-in still failed (so not "unanswered" in the wording).
    private(set) var approvedButFailed = 0
    /// Whether the last strike was one of those.
    private(set) var lastStrikeApproved = false
    /// A push asked for with `hpc-session reconnect` failed while automatic
    /// sign-in was already stopped: no more requests until a sign-in
    /// succeeds.
    private(set) var requestsBlocked = false

    /// The retry wait R Settings > Sessions offers, in minutes.
    static let retryWaitChoices = [5, 10, 15, 30, 60]
    static let defaultRetryWaitMinutes = 15
    static let defaultRetryWait = TimeInterval(defaultRetryWaitMinutes * 60)
    /// The third strike in a row stops everything.
    static let limit = 3

    /// After the first strike R, after the second 3R.
    static func waits(retryWait: TimeInterval) -> [TimeInterval] {
        [retryWait, 3 * retryWait]
    }

    /// A stored or typed retry wait, as one of the choices (15 otherwise).
    static func validRetryWaitMinutes(_ minutes: Int) -> Int {
        retryWaitChoices.contains(minutes) ? minutes : defaultRetryWaitMinutes
    }

    init() {}

    /// When the next automatic push may go out with the default wait.
    var nextPushNotBefore: Date? {
        nextPushNotBefore(retryWait: Self.defaultRetryWait)
    }

    /// When the next automatic push may go out: nil once stopped,
    /// `.distantPast` with no strike.
    func nextPushNotBefore(retryWait: TimeInterval) -> Date? {
        guard stop == nil else {
            return nil
        }
        guard unansweredInARow > 0, let lastUnansweredAt else {
            return .distantPast
        }
        let waits = Self.waits(retryWait: retryWait)
        return lastUnansweredAt.addingTimeInterval(waits[min(unansweredInARow, waits.count) - 1])
    }

    /// A push that did not end in a session: unanswered, not provably
    /// unsent, or (`approved`) approved but the sign-in still failed.
    mutating func pushUnanswered(at date: Date, approved: Bool = false) {
        guard stop == nil else {
            return
        }
        unansweredInARow += 1
        lastUnansweredAt = date
        lastStrikeApproved = approved
        if approved {
            approvedButFailed += 1
        }
        if unansweredInARow >= Self.limit {
            stop = .unanswered
        }
    }

    /// Stops automatic sign-in, or makes a stop stricter (`Stop.strictness`):
    /// a Cancel or a decline that comes while paused after unanswered
    /// pushes is the user's "no", and is kept as such, so neither a request
    /// nor a late success can lift it. A milder reason never replaces a
    /// stricter one.
    mutating func stop(_ reason: Stop) {
        if let current = stop, current.strictness >= reason.strictness {
            return
        }
        stop = reason
    }

    /// See `requestsBlocked`.
    mutating func blockRequests() {
        requestsBlocked = true
    }

    /// The user signed in: everything starts over.
    mutating func reset() {
        self = PushBudget()
    }

    /// A sign-in asked for with `hpc-session reconnect` succeeded: someone
    /// answers again, so the count starts over and requests are no longer
    /// blocked. A stop only the user lifts (a decline, a cancel, an
    /// unreadable record) stays, whole: only their own sign-in at the Mac
    /// lifts it. Returns whether the budget started over.
    @discardableResult
    mutating func requestSucceeded() -> Bool {
        if let stop, stop.onlyTheUserLifts {
            return false
        }
        self = PushBudget()
        return true
    }

    /// An automatic sign-in got its push approved: someone answers again,
    /// so the count starts over. A stop only the user lifts that came
    /// meanwhile (a cancel of another cluster's sign-in, queued behind this
    /// one, say) still stands: only their own sign-in lifts it.
    mutating func pushApproved() {
        let kept = stop.flatMap { $0.onlyTheUserLifts ? $0 : nil }
        self = PushBudget()
        stop = kept
    }

    private enum CodingKeys: String, CodingKey {
        case unansweredInARow
        case lastUnansweredAt
        case stop
        case approvedButFailed
        case lastStrikeApproved
        case requestsBlocked
    }

    /// Strict: a field that is there but does not read throws, and the
    /// caller then treats the whole record as unreadable (stopped). Only an
    /// unfamiliar stop reason (a newer release wrote it) reads, as a stop.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        unansweredInARow = max(0, min(try container.decodeIfPresent(Int.self, forKey: .unansweredInARow) ?? 0, Self.limit))
        lastUnansweredAt = try container.decodeIfPresent(Date.self, forKey: .lastUnansweredAt)
        if container.contains(.stop), try container.decodeNil(forKey: .stop) == false {
            stop = Stop(rawValue: try container.decode(String.self, forKey: .stop)) ?? .declined
        }
        if unansweredInARow >= Self.limit, stop == nil {
            stop = .unanswered
        }
        if unansweredInARow > 0, lastUnansweredAt == nil {
            // A count without a time cannot be waited out: wait from now.
            lastUnansweredAt = Date()
        }
        approvedButFailed = max(0, min(try container.decodeIfPresent(Int.self, forKey: .approvedButFailed) ?? 0, unansweredInARow))
        let lastApproved = try container.decodeIfPresent(Bool.self, forKey: .lastStrikeApproved) ?? false
        lastStrikeApproved = approvedButFailed > 0 && lastApproved
        requestsBlocked = try container.decodeIfPresent(Bool.self, forKey: .requestsBlocked) ?? false
    }

    /// A budget whose record could not be read: stopped until the user
    /// signs in.
    static var unreadable: PushBudget {
        var budget = PushBudget()
        budget.stop = .stateUnreadable
        return budget
    }

    /// Two budgets as one that is at least as strict as either, field by
    /// field: any stop (the stricter reason, `Stop.strictness`), the most
    /// strikes in a row, the latest last strike (so the wait runs from it),
    /// and requests blocked if either says so. Never the one record with
    /// more strikes wholesale: its older timestamp would shorten the wait.
    /// Used for the per-user record and the checkout's at launch, a project
    /// root change, and a quick drop taking back a success.
    static func stricter(_ first: PushBudget, _ second: PushBudget) -> PushBudget {
        var result = PushBudget()
        switch (first.stop, second.stop) {
        case (let one?, let two?):
            result.stop = one.strictness >= two.strictness ? one : two
        case (let one?, nil):
            result.stop = one
        case (nil, let two?):
            result.stop = two
        case (nil, nil):
            break
        }
        result.unansweredInARow = max(first.unansweredInARow, second.unansweredInARow)
        result.lastUnansweredAt = [first.lastUnansweredAt, second.lastUnansweredAt].compactMap { $0 }.max()
        // The wording's details: how many strikes were approved pushes, and
        // whether the latest was.
        let latest = (first.lastUnansweredAt ?? .distantPast) >= (second.lastUnansweredAt ?? .distantPast) ? first : second
        result.approvedButFailed = min(max(first.approvedButFailed, second.approvedButFailed), result.unansweredInARow)
        result.lastStrikeApproved = result.approvedButFailed > 0 && latest.lastStrikeApproved
        if result.unansweredInARow >= Self.limit, result.stop == nil {
            result.stop = .unanswered
        }
        result.requestsBlocked = first.requestsBlocked || second.requestsBlocked
        return result
    }
}

// MARK: - The policy

/// When the app may sign a dropped cluster in again by itself.
struct AutoReconnectPolicy: Equatable {
    enum Mode: String, Codable, Equatable, Sendable {
        /// Only while someone is at the Mac.
        case whilePresent
        /// Also while nobody is, outside quiet hours.
        case alsoWhileAway
    }

    /// Why one dropped cluster waits for the user. (A push problem holds
    /// every cluster: that is the push budget's `stop`.)
    enum Hold: Equatable, Sendable {
        /// While present: every try failed (without a push, or after an
        /// approved one).
        case attemptsUsedUp
        /// The saved password was rejected or has expired.
        case passwordProblem
        /// While away: a day of tries without a session.
        case gaveUp
        /// Reading the saved password was refused: the user denied the
        /// Keychain prompt, or the read failed outright.
        case keychainDenied
        /// The read found no saved password (deleted meanwhile, or Keychain
        /// out of step with its own existence check): waits until a
        /// password is saved again or the user signs in, instead of reading
        /// again at once.
        case passwordMissing
    }

    /// Why the last attempt ended without sending a push (or, for
    /// `failedAfterApproval`, after an approved one).
    enum Setback: Equatable, Sendable {
        /// No connection to the cluster (VPN, network, a refusing login
        /// node), or a shared rash session left alone because it still
        /// answers.
        case noConnection
        /// The old session's master still answers on its socket: it is
        /// never touched, so the attempt waits for it to close.
        case oldSessionOpen
        /// Whether the old session's master is gone could not be told (its
        /// check failed for another reason, or a process that is its master
        /// still runs): it is never signed in over, so the attempt waits
        /// until it is proven gone.
        case oldSessionUnchecked
        /// The saved password could not be read without asking.
        case keychain
        /// It never ran: the sign-in queue stopped before its turn.
        case notQueued
        /// The push was approved, and the sign-in failed after it.
        case failedAfterApproval
    }

    /// Where a dropped cluster's plan stands.
    enum Stage: Equatable, Sendable {
        /// The next attempt may start at `notBefore`.
        case pending(notBefore: Date)
        /// An automatic sign-in was started at `since`.
        case attempting(since: Date)
        /// Waiting for the user.
        case held(Hold)
    }

    /// One dropped cluster.
    struct Plan: Equatable, Sendable {
        var droppedAt: Date
        /// Automatic attempts started (while present: three at most).
        var attempts = 0
        /// Attempts in a row that failed without a push (away backoff).
        var pushFreeFailures = 0
        var stage: Stage
        var lastSetback: Setback?
        /// When the last automatic attempt started.
        var lastAttemptAt: Date?
        /// When that attempt's sign-in helper started, in awake time
        /// (`ProcessInfo.systemUptime`, which stops while the Mac sleeps);
        /// nil while the old session is still being checked. Only an
        /// attempt whose helper ran can have sent a push.
        var helperStartedUptime: TimeInterval?
        /// When a wake or a network change last brought a retry forward
        /// (the last hour's only).
        var earlyRetries: [Date] = []
    }

    /// The older, coarser view of a plan (tests, wording).
    enum State: Equatable {
        case pending(attempts: Int, notBefore: Date)
        case attempting(attempts: Int, since: Date)
        case suspended
    }

    /// What the gate needs to know about the world.
    struct Context: Equatable {
        enum SavedPassword: Equatable {
            case usable
            case missing
            case rejected
        }

        var now: Date
        var mode: Mode
        var quietHours: QuietHours = .standard
        var calendar: Calendar = .current
        var isUserPresent: Bool
        var isNetworkAvailable: Bool = true
        var savedPassword: SavedPassword = .usable
        /// Reading the saved password needs the user (a Keychain prompt).
        var keychainNeedsUser = false
        /// A Keychain read is still out (maybe behind its prompt): a second
        /// one would only queue another prompt behind it.
        var isKeychainReadInFlight = false
        /// The last silent probe read the saved password without a prompt
        /// (what a request from `hpc-session reconnect` needs).
        var isKeychainSilentlyReadable = true
        /// A sign-in runs or waits in the queue.
        var isAnyLoginActive = false
        /// The last save of the automatic sign-in record failed: a strike
        /// could not be recorded, so nothing automatic starts until a save
        /// works again (tried at least every 30 s).
        var isStateUnsaved = false
        /// R: the wait after a first unanswered push (3R after a second).
        var retryWait: TimeInterval = PushBudget.defaultRetryWait
        /// The Mac is fully awake: false from "will sleep" until the full
        /// wake (a dark wake, such as Power Nap, never counts).
        var isSystemAwake = true
    }

    /// Why an automatic push may not start yet.
    enum Blocker: Equatable, Sendable {
        case notDropped
        case held(Hold)
        case signingIn
        case noSavedPassword
        case passwordRejected
        case budgetStopped(PushBudget.Stop)
        case gaveUp
        case quietHours
        case pushBudget
        case retryLater(Setback?)
        case network
        case away
        case keychain
        case stateUnsaved
        case asleep
    }

    enum Gate: Equatable, Sendable {
        case allowed
        /// `until`: the moment this blocker lifts by itself; nil when only
        /// an event can lift it (the user, the network, a sign-in ending).
        case blocked(Blocker, until: Date?)
    }

    struct Decision: Equatable {
        /// Due now, in the order they sign in.
        var start: [ClusterID]
        /// The next moment something may become due by itself.
        var nextCheck: Date?
        /// A cluster waits only for the network to come back.
        var waitsForNetwork = false
        /// The next moment an attempt itself may start: `nextCheck` without
        /// the looks that only check again (an old session still open or
        /// not told gone, a record that could not be saved).
        var nextAttempt: Date?
    }

    /// While present: a failed attempt is retried after this long; OpenSSH
    /// closes a dead master within five minutes (ServerAlive 30 s × 10).
    static let retryDelay: TimeInterval = 150
    static let maximumAttempts = 3
    /// An attempt that never reported an outcome is given up after this
    /// long — well past the login watchdog, so a sign-in still waiting on
    /// Duo is never taken for a lost one.
    static let lostAttemptAfter: TimeInterval = 600
    /// Recent keyboard or mouse input that counts as "at the Mac".
    static let presenceWindow: TimeInterval = 120
    /// While away: waits after push-free failures in a row (then the last,
    /// again and again)…
    static let awayRetryDelays: [TimeInterval] = [150, 5 * 60, 10 * 60, 20 * 60, 30 * 60]
    /// A wake or a network change may bring such a retry forward, but never
    /// closer than this to the last attempt's start…
    static let earlyRetrySpacing: TimeInterval = 120
    /// …and at most this many times an hour per cluster. A flapping network
    /// (a VPN reconnecting in a loop, Wi-Fi roaming) would otherwise run the
    /// sign-in helper several times a minute, each run reading the Keychain
    /// and, when the host answers, sending the saved password.
    static let earlyRetriesPerHour = 3
    /// …for up to this long after the drop.
    static let awayGiveUpAfter: TimeInterval = 24 * 3600
    /// How soon to look again when the old master still answered.
    static let oldSessionRecheck: TimeInterval = 30
    /// No keyboard or mouse input for this long, then some: the user is back.
    static let returnAfterAbsence: TimeInterval = 300
    /// At most one `hpc-session reconnect` accepted per this long.
    static let requestSpacing: TimeInterval = 120

    private(set) var plans: [ClusterID: Plan] = [:]
    private(set) var budget = PushBudget()
    /// The user came back during a retry wait: the next push need not wait
    /// for its end. Only while someone is still at the Mac when the push
    /// would start (`Context.isUserPresent`), never banked for later, and
    /// gone with any strike or stop (once; not persisted).
    private(set) var returnWaiver = false
    /// When the last `hpc-session reconnect` was accepted.
    private(set) var lastRequestAcceptedAt: Date?

    init(
        budget: PushBudget = PushBudget(),
        lastRequestAcceptedAt: Date? = nil,
        provisionalSuccesses: [ClusterID: ProvisionalSuccess] = [:]
    ) {
        self.budget = budget
        self.lastRequestAcceptedAt = lastRequestAcceptedAt
        self.provisionalSuccesses = provisionalSuccesses
    }

    /// A sign-in asked for with `hpc-session reconnect` was running its
    /// helper when the app quit (or, found at the next launch, crashed):
    /// its push may still be on its way and nobody will see how it ends. It
    /// counts as unanswered, and further requests wait for the user.
    mutating func requestLost(at date: Date, mode: Mode) {
        returnWaiver = false
        budget.pushUnanswered(at: date)
        if mode == .whilePresent {
            budget.stop(.unanswered)
        }
        budget.blockRequests()
    }

    /// Keeps the stricter of this budget and `other` (a project root
    /// change meets the new root's record).
    mutating func adoptStricterBudget(_ other: PushBudget) {
        budget = PushBudget.stricter(budget, other)
    }

    var isEmpty: Bool { plans.isEmpty }

    var states: [ClusterID: State] {
        plans.mapValues(Self.state(of:))
    }

    func plan(of id: ClusterID) -> Plan? {
        plans[id]
    }

    func state(of id: ClusterID) -> State? {
        plans[id].map(Self.state(of:))
    }

    private static func state(of plan: Plan) -> State {
        switch plan.stage {
        case .pending(let notBefore):
            return .pending(attempts: plan.attempts, notBefore: notBefore)
        case .attempting(let since):
            return .attempting(attempts: plan.attempts, since: since)
        case .held:
            return .suspended
        }
    }

    // MARK: Events

    /// A live session was lost. A cluster already waiting for the user stays
    /// that way: the drop of a session nobody approved is not news.
    mutating func sessionDropped(_ id: ClusterID, at date: Date) {
        if let success = provisionalSuccesses.removeValue(forKey: id),
           date.timeIntervalSince(success.at) < Self.quickRedropWindow {
            // Up for less than five minutes after an automatic sign-in: that
            // approved push did not end in a lasting session. The strikes
            // its success wiped come back, plus one; nothing that happened
            // since is lifted. One strike per sign-in round: the other
            // clusters its chain signed in (lost in the same event, say)
            // cost nothing more.
            budget = PushBudget.stricter(budget, success.budgetBefore)
            for (other, sibling) in provisionalSuccesses where sibling.chain == success.chain {
                budget = PushBudget.stricter(budget, sibling.budgetBefore)
                provisionalSuccesses[other] = nil
            }
            budget.pushUnanswered(at: date, approved: true)
            returnWaiver = false
        }
        if case .held? = plans[id]?.stage {
            return
        }
        plans[id] = Plan(droppedAt: date, stage: .pending(notBefore: date))
    }

    /// An automatic sign-in whose push was approved: when, the budget as
    /// it was before its success started it over, and the sign-in round it
    /// belongs to (`chain`: when that automatic sign-in started; the
    /// clusters of one start share it). Saved in the record, so a relaunch
    /// within the window still takes a quick drop back.
    struct ProvisionalSuccess: Equatable, Sendable, Codable {
        var at: Date
        var budgetBefore: PushBudget
        var chain: Date
    }

    /// Automatic successes of the last `quickRedropWindow`, by cluster. A
    /// drop that soon is a strike, like an approved push after which the
    /// sign-in failed, with the strikes the success wiped restored:
    /// otherwise an authenticate-then-die loop would only be bounded by the
    /// user's patience.
    private(set) var provisionalSuccesses: [ClusterID: ProvisionalSuccess] = [:]
    static let quickRedropWindow: TimeInterval = 5 * 60

    /// Successes that have stood `quickRedropWindow` are final.
    mutating func confirmSuccesses(at date: Date) {
        for (id, success) in provisionalSuccesses where date.timeIntervalSince(success.at) >= Self.quickRedropWindow {
            provisionalSuccesses[id] = nil
        }
    }

    /// The user disconnected, switched the cluster off or paused it, or it
    /// is live again: nothing to come back to.
    mutating func forget(_ id: ClusterID) {
        plans[id] = nil
    }

    /// The setting was switched off: every plan goes, the budget stays.
    mutating func reset() {
        plans = [:]
    }

    /// Clusters due now by their own schedule alone (no gate).
    func due(at date: Date) -> [ClusterID] {
        plans.compactMap { id, plan in
            if case .pending(let notBefore) = plan.stage, notBefore <= date {
                return id
            }
            return nil
        }
        .sorted { $0.rawValue < $1.rawValue }
    }

    mutating func attemptStarted(_ id: ClusterID, at date: Date) {
        guard var plan = plans[id], case .pending = plan.stage else {
            return
        }
        plan.attempts += 1
        plan.stage = .attempting(since: date)
        plan.lastAttemptAt = date
        plan.helperStartedUptime = nil
        plans[id] = plan
    }

    /// The attempt's sign-in helper starts now (`uptime`: awake time): from
    /// here on it may send a push.
    mutating func helperStarted(_ id: ClusterID, uptime: TimeInterval) {
        guard case .attempting? = plans[id]?.stage else {
            return
        }
        plans[id]?.helperStartedUptime = uptime
    }

    /// Attempts that never reported back (and are no longer queued, running
    /// or being checked: `stillRunning`). One whose helper never started
    /// sent no push: it goes back to pending, no strike, no try spent. One
    /// whose helper started is given `lostAttemptAfter` of awake time
    /// (`uptime`, so a Mac asleep meanwhile does not hurry it), then goes
    /// back to pending, or to the user once the tries ran out: nothing
    /// proves it sent no push, so it is a strike, in either mode.
    mutating func sweepLostAttempts(at date: Date, uptime: TimeInterval, mode: Mode = .whilePresent, stillRunning: Set<ClusterID> = []) {
        for (id, plan) in plans {
            guard case .attempting = plan.stage, !stillRunning.contains(id) else {
                continue
            }
            guard let started = plan.helperStartedUptime else {
                plans[id]?.attempts = max(plan.attempts - 1, 0)
                plans[id]?.stage = .pending(notBefore: date)
                continue
            }
            guard uptime - started >= Self.lostAttemptAfter else {
                continue
            }
            returnWaiver = false
            budget.pushUnanswered(at: date)
            switch mode {
            case .whilePresent:
                // As for a push reported unanswered: at the Mac, nobody
                // answered, so everything waits for the user.
                budget.stop(.unanswered)
                plans[id]?.stage = plan.attempts < Self.maximumAttempts ? .pending(notBefore: date) : .held(.attemptsUsedUp)
            case .alsoWhileAway:
                plans[id]?.stage = .pending(notBefore: date)
            }
        }
    }

    /// Records how a sign-in of `id` ended. `duo` is what it did about Duo;
    /// nil infers it from the outcome alone (the older contract: `.failed`
    /// and `.skipped` sent no push, everything else may have).
    ///
    /// The push budget counts every push, automatic or not and whatever
    /// became of the plan meanwhile; only the plan's own schedule depends on
    /// the mode.
    mutating func record(
        _ outcome: LoginOutcome,
        for id: ClusterID,
        automatic: Bool,
        at date: Date,
        duo: DuoPush? = nil,
        mode: Mode = .whilePresent
    ) {
        let duo = duo ?? Self.inferredPush(for: outcome)
        // The sign-in round this attempt belongs to.
        let chain = plans[id]?.lastAttemptAt
        if case .succeeded = outcome {
            plans[id] = nil
            // A manual sign-in means the user is here; an automatic one
            // that got a push approved proves someone answers again.
            if !automatic {
                budget.reset()
                returnWaiver = false
                provisionalSuccesses = [:]
            } else if duo == .approved {
                // A quick drop takes this back (`sessionDropped`).
                provisionalSuccesses[id] = ProvisionalSuccess(at: date, budgetBefore: budget, chain: chain ?? date)
                budget.pushApproved()
                returnWaiver = false
            }
            return
        }
        chargeBudget(for: outcome, duo: duo, at: date, mode: mode)
        guard automatic, var plan = plans[id], case .attempting = plan.stage else {
            return
        }
        switch outcome {
        case .skipped:
            plan.lastSetback = .notQueued
            switch mode {
            case .whilePresent:
                plan.stage = .pending(notBefore: date.addingTimeInterval(Self.retryDelay))
            case .alsoWhileAway:
                plan.attempts = max(plan.attempts - 1, 0)
                plan.stage = .pending(notBefore: date.addingTimeInterval(Self.oldSessionRecheck))
            }
        case .cancelled:
            // The budget's stop holds it, in either mode.
            plan.lastSetback = nil
            plan.stage = .pending(notBefore: date)
        case .passwordRejected, .passwordExpired:
            plan.stage = .held(.passwordProblem)
        default:
            switch duo {
            case .declined, .unknown, .unanswered, .unproven:
                // Its next try waits for the budget (or the user).
                plan.pushFreeFailures = 0
                plan.lastSetback = nil
                plan.stage = .pending(notBefore: date)
            case .approved, .none:
                plan.lastSetback = duo == .approved ? .failedAfterApproval : .noConnection
                switch mode {
                case .whilePresent:
                    plan.stage = plan.attempts < Self.maximumAttempts
                        ? .pending(notBefore: date.addingTimeInterval(Self.retryDelay))
                        : .held(.attemptsUsedUp)
                case .alsoWhileAway where duo == .approved:
                    // A strike: the budget spaces the next push.
                    plan.pushFreeFailures = 0
                    plan.stage = .pending(notBefore: date)
                case .alsoWhileAway:
                    plan.pushFreeFailures += 1
                    let delays = Self.awayRetryDelays
                    let wait = delays[min(plan.pushFreeFailures, delays.count) - 1]
                    plan.stage = .pending(notBefore: date.addingTimeInterval(wait))
                }
            }
        }
        plans[id] = plan
    }

    /// What a failed sign-in's push means for every cluster.
    /// - Cancelled: nothing automatic until the user signs in.
    /// - Declined (or unknown): the same.
    /// - Unanswered (or not provably unsent): a strike; at the Mac it also
    ///   stops everything, as a push nobody there answered says nobody is.
    /// - Approved, the sign-in failing after it: a strike while away only
    ///   (at the Mac it is retried a few times, like a failure without a
    ///   push).
    /// A rejected or expired password is the saved password's problem, not
    /// the budget's.
    private mutating func chargeBudget(for outcome: LoginOutcome, duo: DuoPush, at date: Date, mode: Mode) {
        switch outcome {
        case .cancelled:
            budget.stop(.cancelled)
            returnWaiver = false
            return
        case .passwordRejected, .passwordExpired, .skipped:
            return
        default:
            break
        }
        if duo != .none {
            // The push the user's return let through has gone out.
            returnWaiver = false
        }
        switch duo {
        case .declined, .unknown:
            budget.stop(.declined)
        case .unanswered, .unproven:
            budget.pushUnanswered(at: date)
            if mode == .whilePresent {
                budget.stop(.unanswered)
            }
        case .approved:
            if mode == .alsoWhileAway {
                budget.pushUnanswered(at: date, approved: true)
            }
        case .none:
            break
        }
    }

    /// A queued automatic sign-in that never ran: the queue stopped first
    /// (another cluster's push failed, or the user cancelled). No push.
    /// `notBefore`: the wait of the cluster whose failure stopped the
    /// queue. The clusters behind it take the same wait: they would only
    /// repeat the same failing leg (the shared rash sign-in, say) at once.
    mutating func notAttempted(_ id: ClusterID, at date: Date, mode: Mode = .whilePresent, notBefore: Date? = nil) {
        guard var plan = plans[id], case .attempting = plan.stage else {
            return
        }
        plan.lastSetback = .notQueued
        switch mode {
        case .whilePresent:
            plan.stage = .pending(notBefore: max(date.addingTimeInterval(Self.retryDelay), notBefore ?? date))
        case .alsoWhileAway:
            plan.attempts = max(plan.attempts - 1, 0)
            plan.stage = .pending(notBefore: max(date, notBefore ?? date))
        }
        plans[id] = plan
    }

    /// An automatic sign-in that could not even be queued (a setting it
    /// needs is missing, such as the jump host on the rash route): no push.
    /// Looked at again after a while, never at once, so a setting that stays
    /// missing cannot turn into a busy loop.
    mutating func couldNotStart(_ id: ClusterID, at date: Date) {
        guard var plan = plans[id], case .attempting = plan.stage else {
            return
        }
        plan.attempts = max(plan.attempts - 1, 0)
        plan.lastSetback = .notQueued
        plan.stage = .pending(notBefore: date.addingTimeInterval(Self.retryDelay))
        plans[id] = plan
    }

    /// The cluster was already signing in (the user's own sign-in took it
    /// first): this attempt never ran. Its outcome is the user's.
    mutating func superseded(_ id: ClusterID, at date: Date) {
        guard var plan = plans[id], case .attempting = plan.stage else {
            return
        }
        plan.attempts = max(plan.attempts - 1, 0)
        plan.lastSetback = nil
        plan.stage = .pending(notBefore: date)
        plans[id] = plan
    }

    /// The saved password could not be read for an automatic sign-in. No
    /// helper ran, no push.
    /// - `denied`: the user said no to the prompt (or the read failed
    ///   outright). Nothing asks again by itself: the cluster waits for the
    ///   user, in either mode.
    /// - Otherwise the read needed someone (no prompt allowed while away) or
    ///   the prompt went unanswered. While away the gate waits for someone
    ///   to be there; at the Mac the next try is in ten minutes.
    mutating func keychainUnavailable(_ id: ClusterID, at date: Date, mode: Mode = .whilePresent, denied: Bool = false, notFound: Bool = false) {
        guard var plan = plans[id], case .attempting = plan.stage else {
            return
        }
        plan.lastSetback = .keychain
        if notFound {
            plan.attempts = max(plan.attempts - 1, 0)
            plan.stage = .held(.passwordMissing)
        } else if denied {
            plan.attempts = max(plan.attempts - 1, 0)
            plan.stage = .held(.keychainDenied)
        } else {
            switch mode {
            case .whilePresent:
                plan.stage = plan.attempts < Self.maximumAttempts
                    ? .pending(notBefore: date.addingTimeInterval(Self.lostAttemptAfter))
                    : .held(.attemptsUsedUp)
            case .alsoWhileAway:
                plan.attempts = max(plan.attempts - 1, 0)
                plan.stage = .pending(notBefore: date)
            }
        }
        plans[id] = plan
    }

    /// A Keychain prompt was denied before (this run or an earlier one): a
    /// new drop waits for the user instead of asking again by itself.
    mutating func holdForDeniedKeychain(_ id: ClusterID) {
        guard var plan = plans[id], case .pending = plan.stage else {
            return
        }
        plan.lastSetback = .keychain
        plan.stage = .held(.keychainDenied)
        plans[id] = plan
    }

    /// A password was saved: clusters held because none was found try again.
    mutating func passwordSaved(at date: Date) {
        for (id, plan) in plans where plan.stage == .held(.passwordMissing) {
            plans[id]?.stage = .pending(notBefore: date)
        }
    }

    /// A prompt that outlived its read was answered: Allow lets every
    /// cluster waiting on the Keychain try at once, Deny holds them.
    mutating func keychainAnswered(allowed: Bool, at date: Date) {
        for (id, plan) in plans {
            switch plan.stage {
            case .held(.keychainDenied) where allowed:
                plans[id]?.stage = .pending(notBefore: date)
            case .pending(let notBefore) where plan.lastSetback == .keychain:
                plans[id]?.stage = allowed ? .pending(notBefore: min(notBefore, date)) : .held(.keychainDenied)
            default:
                break
            }
        }
    }

    /// The old session's master still answers on its socket, so the sign-in
    /// did not start (it would only find that master and leave it). Looked
    /// at again shortly; no attempt counted.
    mutating func oldSessionStillOpen(_ id: ClusterID, at date: Date) {
        guard var plan = plans[id], case .attempting = plan.stage else {
            return
        }
        plan.attempts = max(plan.attempts - 1, 0)
        plan.lastSetback = .oldSessionOpen
        plan.stage = .pending(notBefore: date.addingTimeInterval(Self.oldSessionRecheck))
        plans[id] = plan
    }

    /// Whether the old session's master is gone could not be told, so the
    /// sign-in did not start (nothing is ever signed in over a master that
    /// may be live). Looked at again shortly; no attempt counted, and the
    /// saved password was not read.
    mutating func oldSessionUnchecked(_ id: ClusterID, at date: Date) {
        guard var plan = plans[id], case .attempting = plan.stage else {
            return
        }
        plan.attempts = max(plan.attempts - 1, 0)
        plan.lastSetback = .oldSessionUnchecked
        plan.stage = .pending(notBefore: date.addingTimeInterval(Self.oldSessionRecheck))
        plans[id] = plan
    }

    /// The user stopped every sign-in ("Cancel sign-in"): nothing automatic
    /// until they sign in themselves, in either mode, whether or not a
    /// cluster had dropped yet.
    mutating func userCancelledEverything(at date: Date) {
        budget.stop(.cancelled)
        returnWaiver = false
        for (id, plan) in plans {
            if case .attempting = plan.stage {
                plans[id]?.stage = .pending(notBefore: date)
            }
        }
    }

    /// An automatic attempt counted as a push that did not end in a
    /// session (unanswered, not provably unsent, or approved with the
    /// sign-in failing after it): when, the identity it signed in (its
    /// control socket), and the budget just before and right after its
    /// charge.
    struct ChargedAttempt: Equatable, Sendable {
        var at: Date
        var identity: String
        var budgetBefore: PushBudget
        var budgetAfter: PushBudget
        /// The sign-in round it belonged to (`ProvisionalSuccess.chain`).
        var chain: Date? = nil
    }

    /// A session of the identity a charged attempt signed in came up soon
    /// after it (the helper was given up on during a slow verify, say): its
    /// push was approved after all. Exactly that attempt's charge is taken
    /// back, and only while nothing has changed the budget since: another
    /// strike, a decline, a cancel, a request blocked, a sign-in. A late
    /// success never lifts or weakens anything but the strike (and the
    /// pause it alone caused) of that attempt. A drop within
    /// `quickRedropWindow` charges it again. Returns whether it took the
    /// charge back.
    @discardableResult
    mutating func lateSuccess(_ id: ClusterID, of charge: ChargedAttempt, identity: String, at date: Date) -> Bool {
        guard identity == charge.identity, budget == charge.budgetAfter else {
            return false
        }
        budget = charge.budgetBefore
        // Its round's, so a round still costs one strike on a quick drop.
        provisionalSuccesses[id] = ProvisionalSuccess(at: date, budgetBefore: charge.budgetBefore, chain: charge.chain ?? charge.at)
        return true
    }

    /// An automatic sign-in's helper was running when the app quit (or, found
    /// at the next launch, when it crashed): a push may still be on its way,
    /// and nobody will see how it ends, so it is a strike. At the Mac it
    /// also stops everything, as a push reported unanswered does there.
    mutating func automaticSignInLost(at date: Date, mode: Mode) {
        returnWaiver = false
        budget.pushUnanswered(at: date)
        if mode == .whilePresent {
            budget.stop(.unanswered)
        }
    }

    /// Someone is back at the Mac (hardware input after `returnAfterAbsence`
    /// without any). While away and a retry wait runs (one or two unanswered
    /// pushes, nothing stopped, outside quiet hours), the next push is due
    /// now instead of at the end of the wait: whoever is back can answer it.
    /// Once per return; the push counts like any other. It holds only while
    /// they are still there when the push would start (left again, the
    /// wait stands: a network that returns later pushes nobody), and any
    /// strike ends it. Returns whether it changed anything.
    @discardableResult
    mutating func userReturned(in context: Context) -> Bool {
        guard context.mode == .alsoWhileAway, !returnWaiver, budget.stop == nil, budget.unansweredInARow > 0,
              let next = budget.nextPushNotBefore(retryWait: context.retryWait), next > context.now,
              !context.quietHours.contains(context.now, calendar: context.calendar),
              plans.values.contains(where: {
                  if case .pending = $0.stage {
                      return true
                  }
                  return false
              }) else {
            return false
        }
        returnWaiver = true
        return true
    }

    /// Why `hpc-session reconnect` is refused now.
    enum RequestRefusal: Equatable, Sendable {
        case noSavedPassword
        case passwordRejected
        /// Reading the saved password would need a prompt (or one is up).
        case keychain
        case signingIn
        case tooSoon(until: Date)
        /// A requested push failed while automatic sign-in was stopped (or
        /// was lost to a quit or a crash).
        case blocked
        /// The automatic sign-in record cannot be saved, so the request's
        /// push could not be counted.
        case stateUnsaved
        /// Automatic sign-in stopped for a reason only the user lifts, at
        /// the Mac: a declined push (or one whose answer could not be
        /// told), a cancel, or an unreadable record.
        case stopped(PushBudget.Stop)
        /// Inside quiet hours (the user may be asleep), and the caller did
        /// not say the user asked for this sign-in now; `until`: when they
        /// end.
        case quietHours(until: Date?)
    }

    /// THE decision for `hpc-session reconnect`: it is treated like
    /// pressing Connect (a retry wait and a pause after unanswered pushes
    /// do not hold it back), within its own limits. It never overrides the
    /// user's "no": after a decline, a cancel or an unreadable record it is
    /// refused until they sign in at the Mac. Inside quiet hours it is
    /// refused unless the caller says the user asked for it now
    /// (`userAskedNow`: `hpc-session reconnect --now-in-quiet-hours`).
    /// nil: accept it.
    func mayAcceptRequest(in context: Context, userAskedNow: Bool = false) -> RequestRefusal? {
        // What only the user can lift comes first, so the answer (and the
        // hint `hpc-session status` gives) names that, not something that
        // passes by itself (a sign-in running, the 2 minutes).
        if let stop = budget.stop, stop.onlyTheUserLifts {
            return .stopped(stop)
        }
        switch context.savedPassword {
        case .missing:
            return .noSavedPassword
        case .rejected:
            return .passwordRejected
        case .usable:
            break
        }
        if budget.requestsBlocked {
            return .blocked
        }
        if context.isStateUnsaved {
            return .stateUnsaved
        }
        if context.keychainNeedsUser || context.isKeychainReadInFlight || !context.isKeychainSilentlyReadable {
            return .keychain
        }
        if context.isAnyLoginActive {
            return .signingIn
        }
        if let quiet = Self.quietHoursRefusal(in: context, userAskedNow: userAskedNow) {
            return quiet
        }
        if let last = lastRequestAcceptedAt, context.now < last.addingTimeInterval(Self.requestSpacing) {
            return .tooSoon(until: last.addingTimeInterval(Self.requestSpacing))
        }
        return nil
    }

    /// A request was accepted: the next one waits `requestSpacing`.
    mutating func requestAccepted(at date: Date) {
        lastRequestAcceptedAt = date
    }

    /// It was not after all (its record could not be saved, so nothing
    /// started): the spacing is what it was before.
    mutating func requestNotAccepted(previous: Date?) {
        lastRequestAcceptedAt = previous
    }

    /// Asked again before each cluster of an accepted request, right
    /// before its helper runs: an earlier cluster's push, a cancel or a
    /// record that stopped saving may have changed what the request may do
    /// since it was accepted. nil: go on.
    func mayContinueRequest(in context: Context, userAskedNow: Bool = false) -> RequestRefusal? {
        if let stop = budget.stop, stop.onlyTheUserLifts {
            return .stopped(stop)
        }
        if case .rejected = context.savedPassword {
            return .passwordRejected
        }
        if budget.requestsBlocked {
            return .blocked
        }
        if context.isStateUnsaved {
            return .stateUnsaved
        }
        // A request that reaches quiet hours while it runs stops there.
        return Self.quietHoursRefusal(in: context, userAskedNow: userAskedNow)
    }

    /// Quiet hours are the user's sleep: a request is no reason to push
    /// their phone then, unless they asked for it now themselves. They hold
    /// in either mode, with the lead automatic sign-ins keep: none starts
    /// in the last `quietHoursLead` before they begin either (the rash leg,
    /// then the cluster's, could still push well into them).
    private static func quietHoursRefusal(in context: Context, userAskedNow: Bool) -> RequestRefusal? {
        guard !userAskedNow,
              let end = context.quietHours.end(
                  ofStretchTouching: context.now,
                  through: context.now.addingTimeInterval(Self.quietHoursLead),
                  calendar: context.calendar
              ) else {
            return nil
        }
        return .quietHours(until: end)
    }

    /// How a sign-in asked for with `hpc-session reconnect` ended: a
    /// failure counts like the user's own, and a push of it that failed
    /// while automatic sign-in was already stopped blocks further requests
    /// (so at most one more push goes unanswered than automatic sign-in
    /// alone allows). `whileStopped`: whether automatic sign-in was stopped
    /// when this cluster's helper started (not when the request was
    /// accepted). A success starts the count over, but never lifts a stop
    /// only the user lifts (`PushBudget.requestSucceeded`).
    mutating func recordRequested(_ outcome: LoginOutcome, for id: ClusterID, at date: Date, duo: DuoPush, mode: Mode, whileStopped: Bool) {
        if case .succeeded = outcome {
            plans[id] = nil
            if budget.requestSucceeded() {
                returnWaiver = false
                provisionalSuccesses = [:]
            }
            return
        }
        record(outcome, for: id, automatic: false, at: date, duo: duo, mode: mode)
        if whileStopped, [.declined, .unknown, .unanswered, .unproven].contains(duo) {
            budget.blockRequests()
        }
    }

    /// Wake or a new network: while away, a retry waiting out a push-free
    /// failure is brought forward (the budget and quiet hours still apply),
    /// but to no less than `earlyRetrySpacing` after the last attempt
    /// started, and at most `earlyRetriesPerHour` times an hour; otherwise
    /// the normal backoff stands.
    mutating func connectivityChanged(at date: Date, mode: Mode) {
        guard mode == .alsoWhileAway else {
            return
        }
        for (id, plan) in plans {
            guard case .pending(let notBefore) = plan.stage, notBefore > date,
                  let setback = plan.lastSetback, setback != .keychain, setback != .failedAfterApproval else {
                continue
            }
            let recent = plan.earlyRetries.filter { date.timeIntervalSince($0) < 3600 }
            guard recent.count < Self.earlyRetriesPerHour else {
                continue
            }
            let floor = plan.lastAttemptAt.map { $0.addingTimeInterval(Self.earlyRetrySpacing) } ?? date
            let due = max(date, floor)
            guard due < notBefore else {
                continue
            }
            plans[id]?.earlyRetries = recent + [date]
            plans[id]?.stage = .pending(notBefore: due)
        }
    }

    /// While away: a drop nobody could fix for a day waits for the user.
    mutating func expire(at date: Date, mode: Mode) {
        guard mode == .alsoWhileAway else {
            return
        }
        for (id, plan) in plans {
            if case .pending = plan.stage, date.timeIntervalSince(plan.droppedAt) >= Self.awayGiveUpAfter {
                plans[id]?.stage = .held(.gaveUp)
            }
        }
    }

    // MARK: The gate

    /// THE decision: may an automatic sign-in of `id` — and so a Duo push —
    /// start now? Every automatic attempt goes through here, and so does
    /// every cluster of an automatic sign-in before its turn comes.
    func mayStartAutomaticPush(for id: ClusterID, in context: Context) -> Gate {
        guard let plan = plans[id] else {
            return .blocked(.notDropped, until: nil)
        }
        let notBefore: Date
        switch plan.stage {
        case .held(let hold):
            return .blocked(.held(hold), until: nil)
        case .attempting:
            return .blocked(.signingIn, until: nil)
        case .pending(let date):
            notBefore = date
        }
        if context.isAnyLoginActive {
            return .blocked(.signingIn, until: nil)
        }
        return pushGate(for: plan, notBefore: notBefore, in: context)
    }

    /// May the next cluster of an automatic sign-in now in progress push?
    /// The same rules as `mayStartAutomaticPush`, for a plan that is
    /// already attempting: an earlier cluster's push may have stopped the
    /// budget, and quiet hours may have begun meanwhile.
    func mayContinueAutomaticSignIn(of id: ClusterID, in context: Context) -> Gate {
        guard let plan = plans[id] else {
            return .blocked(.notDropped, until: nil)
        }
        guard case .attempting = plan.stage else {
            return mayStartAutomaticPush(for: id, in: context)
        }
        // This sign-in already holds the password.
        var context = context
        context.keychainNeedsUser = false
        context.isKeychainReadInFlight = false
        return pushGate(for: plan, notBefore: context.now, in: context)
    }

    private func pushGate(for plan: Plan, notBefore: Date, in context: Context) -> Gate {
        switch context.savedPassword {
        case .missing:
            return .blocked(.noSavedPassword, until: nil)
        case .rejected:
            return .blocked(.passwordRejected, until: nil)
        case .usable:
            break
        }
        // One person answers every push, whichever mode asked.
        if let stop = budget.stop {
            return .blocked(.budgetStopped(stop), until: nil)
        }
        if context.isStateUnsaved {
            return .blocked(.stateUnsaved, until: context.now.addingTimeInterval(Self.oldSessionRecheck))
        }
        // Never from a dark wake (Power Nap with the lid shut): a push then
        // reaches a phone nobody looks at, and the session is lost again
        // at the next sleep.
        if !context.isSystemAwake {
            return .blocked(.asleep, until: nil)
        }
        if context.isKeychainReadInFlight {
            return .blocked(.keychain, until: nil)
        }
        switch context.mode {
        case .whilePresent:
            let (start, reason) = earliestStart(of: plan, notBefore: notBefore, quietHours: nil, in: context)
            if start > context.now {
                return .blocked(reason, until: start)
            }
            if !context.isNetworkAvailable {
                return .blocked(.network, until: nil)
            }
            if !context.isUserPresent {
                return .blocked(.away, until: nil)
            }
            return .allowed
        case .alsoWhileAway:
            let giveUpAt = plan.droppedAt.addingTimeInterval(Self.awayGiveUpAfter)
            if context.now >= giveUpAt {
                return .blocked(.gaveUp, until: nil)
            }
            // Only someone at the Mac can answer the Keychain prompt: no
            // clock lifts this.
            if context.keychainNeedsUser && !context.isUserPresent {
                return .blocked(.keychain, until: nil)
            }
            let (start, reason) = earliestStart(of: plan, notBefore: notBefore, quietHours: context.quietHours, in: context)
            if start >= giveUpAt {
                // The next chance falls after the day is up: there is none.
                return .blocked(.gaveUp, until: giveUpAt)
            }
            if start > context.now {
                return .blocked(reason, until: start)
            }
            if !context.isNetworkAvailable {
                return .blocked(.network, until: nil)
            }
            return .allowed
        }
    }

    /// The first moment the plan's own wait, the push budget and (while
    /// away) quiet hours all allow a push, and which of them decided it. A
    /// wait that ends inside quiet hours runs on until they end.
    private func earliestStart(of plan: Plan, notBefore: Date, quietHours: QuietHours?, in context: Context) -> (Date, Blocker) {
        var start = context.now
        var reason = Blocker.retryLater(plan.lastSetback)
        if notBefore > start {
            start = notBefore
        }
        // A return lets the push skip the wait only with someone still here.
        let waived = returnWaiver && context.isUserPresent
        if !waived, let budgetStart = budget.nextPushNotBefore(retryWait: context.retryWait), budgetStart > start {
            start = budgetStart
            reason = .pushBudget
        }
        // A sign-in started just before quiet hours could still push well
        // into them (the rash leg, then the cluster's): none starts in the
        // last `quietHoursLead` before they begin either. The whole interval
        // counts, so a window shorter than the lead is not stepped over.
        if let quietEnd = quietHours?.end(ofStretchTouching: start, through: start.addingTimeInterval(Self.quietHoursLead), calendar: context.calendar) {
            start = quietEnd
            reason = .quietHours
        }
        return (start, reason)
    }

    /// No automatic sign-in starts this close before quiet hours begin.
    static let quietHoursLead: TimeInterval = 10 * 60

    /// Who may start now, and when to look again.
    func decide(_ context: Context) -> Decision {
        var start: [ClusterID] = []
        var nextCheck: Date?
        var nextAttempt: Date?
        var waitsForNetwork = false
        for id in plans.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            switch mayStartAutomaticPush(for: id, in: context) {
            case .allowed:
                start.append(id)
            case .blocked(let blocker, let until?) where until > context.now:
                nextCheck = min(nextCheck ?? until, until)
                switch blocker {
                case .retryLater(.oldSessionOpen?), .retryLater(.oldSessionUnchecked?), .stateUnsaved:
                    break
                default:
                    nextAttempt = min(nextAttempt ?? until, until)
                }
            case .blocked(.network, _):
                waitsForNetwork = true
            case .blocked:
                break
            }
        }
        return Decision(start: start, nextCheck: nextCheck, waitsForNetwork: waitsForNetwork, nextAttempt: nextAttempt)
    }

    // MARK: Wording

    /// What happens next for `id`, in words the session bar, the menu and the
    /// notification share.
    func nextStep(for id: ClusterID, in context: Context, isSigningIn: Bool) -> ReconnectNext {
        guard let plan = plans[id] else {
            return isSigningIn ? .signingIn : .signInToContinue
        }
        if case .attempting = plan.stage {
            return .signingInAgain
        }
        // Not the app's attempt: only the user starts one now.
        if isSigningIn {
            return .signingIn
        }
        switch mayStartAutomaticPush(for: id, in: context) {
        case .allowed:
            return .signingInAgain
        case .blocked(let blocker, let until):
            switch blocker {
            case .notDropped, .noSavedPassword:
                return .signInToContinue
            case .held(let hold):
                return .waiting(Self.reason(for: hold))
            case .signingIn:
                return .afterCurrentSignIn
            case .passwordRejected:
                return .waiting(.passwordRejected)
            case .budgetStopped(let stop):
                return .waiting(Self.reason(for: stop, budget: budget))
            case .gaveUp:
                return .waiting(.gaveUp)
            case .quietHours:
                return until.map { .quietHoursUntil($0) } ?? .signInToContinue
            case .pushBudget, .retryLater:
                // At the Mac only, a timed retry also needs someone there.
                guard let until, context.mode == .alsoWhileAway || context.isUserPresent else {
                    return .whenYouAreBack
                }
                if blocker == .pushBudget {
                    return .nextTry(until, budget.lastStrikeApproved ? .failedAfterApproval : .pushUnanswered)
                }
                switch plan.lastSetback {
                case .oldSessionOpen?:
                    return .oldSessionClosing
                case .oldSessionUnchecked?:
                    return .oldSessionUnchecked
                case .noConnection?:
                    return .nextTry(until, .noConnection)
                case .failedAfterApproval?:
                    return .nextTry(until, .failedAfterApproval)
                case .keychain? where context.keychainNeedsUser:
                    return .waiting(.keychain)
                case .keychain?, .notQueued?, nil:
                    return .nextTry(until, nil)
                }
            case .network:
                return .whenNetworkReturns
            case .away:
                return .whenYouAreBack
            case .keychain:
                return .waiting(.keychain)
            case .stateUnsaved:
                return .recordUnsaved
            case .asleep:
                return .whenAwake
            }
        }
    }

    private static func reason(for hold: Hold) -> ReconnectNext.WaitReason {
        switch hold {
        case .attemptsUsedUp:
            return .attemptsUsedUp
        case .passwordProblem:
            return .passwordRejected
        case .gaveUp:
            return .gaveUp
        case .keychainDenied:
            return .keychain
        case .passwordMissing:
            return .passwordMissing
        }
    }

    static func reason(for stop: PushBudget.Stop, budget: PushBudget) -> ReconnectNext.WaitReason {
        switch stop {
        case .declined:
            return .pushDeclined
        case .cancelled:
            return .cancelled
        case .stateUnreadable:
            return .stateUnreadable
        case .unanswered:
            let count = max(budget.unansweredInARow, 1)
            if budget.approvedButFailed > 0 {
                return .pushesWithoutSession(count)
            }
            return count == 1 ? .pushUnanswered : .pushesUnanswered(count)
        }
    }

    private static func inferredPush(for outcome: LoginOutcome) -> DuoPush {
        switch outcome {
        case .succeeded(let passwordVerified):
            return passwordVerified ? .approved : .none
        case .failed, .skipped, .passwordRejected:
            return .none
        case .duoNotApproved:
            return .unknown
        case .timedOut, .jumpHostFailed, .passwordExpired, .cancelled:
            return .unproven
        }
    }
}

// MARK: - Wording

/// What happens next after a drop, as one phrase the session bar, the
/// menu bar and the drop notification share, so they never disagree.
enum ReconnectNext: Equatable {
    enum WaitReason: Equatable {
        case pushDeclined
        case pushUnanswered
        case pushesUnanswered(Int)
        /// Strikes that include approved pushes after which the sign-in
        /// failed.
        case pushesWithoutSession(Int)
        case cancelled
        case attemptsUsedUp
        case passwordRejected
        case keychain
        case passwordMissing
        case stateUnreadable
        case gaveUp

        /// What the app waits for the user about: "push declined", …
        var phrase: String {
            switch self {
            case .pushDeclined:
                return "push declined"
            case .pushUnanswered:
                return "Duo push not answered"
            case .pushesUnanswered(let count):
                return "\(count) Duo pushes went unanswered"
            case .pushesWithoutSession(let count):
                return count == 1 ? "a Duo push did not end in a session" : "\(count) Duo pushes in a row did not end in a session"
            case .cancelled:
                return "sign-in cancelled"
            case .attemptsUsedUp:
                return "every try failed"
            case .passwordRejected:
                return "the saved password was rejected"
            case .keychain:
                return "allow Keychain access"
            case .passwordMissing:
                return "no saved password found"
            case .stateUnreadable:
                return "the record of earlier Duo pushes could not be read"
            case .gaveUp:
                return "automatic tries stop 24 h after a drop"
            }
        }
    }

    enum RetryReason: Equatable {
        case pushUnanswered
        case noConnection
        case failedAfterApproval
    }

    /// Nothing automatic will happen: the user signs in.
    case signInToContinue
    /// A sign-in the user started is running.
    case signingIn
    /// An automatic sign-in is running (or starting now).
    case signingInAgain
    /// Another sign-in runs first.
    case afterCurrentSignIn
    case whenYouAreBack
    case whenNetworkReturns
    case oldSessionClosing
    /// The old session could not be checked: looked at again shortly.
    case oldSessionUnchecked
    /// The automatic sign-in record cannot be saved (a full disk, say), so
    /// a push could not be counted: tried again shortly.
    case recordUnsaved
    /// The Mac sleeps (or is in a dark wake): once it is fully awake.
    case whenAwake
    case quietHoursUntil(Date)
    case nextTry(Date, RetryReason?)
    case waiting(WaitReason)

    /// Whether the app will act by itself (the notification says "signing
    /// in again" only then).
    var isAutomatic: Bool {
        switch self {
        case .signInToContinue, .signingIn, .waiting:
            return false
        default:
            return true
        }
    }

    func text(now: Date, calendar: Calendar = .current) -> String {
        switch self {
        case .signInToContinue:
            return "sign in to continue"
        case .signingIn:
            return "signing in…"
        case .signingInAgain:
            return "signing in again: approve the Duo push on your phone"
        case .afterCurrentSignIn:
            return "signs in again after the current sign-in"
        case .whenYouAreBack:
            return "signs in again when you're back"
        case .whenNetworkReturns:
            return "signs in again when the network is back"
        case .oldSessionClosing:
            return "signs in again once the old session has closed"
        case .oldSessionUnchecked:
            return "the old session could not be checked: looking again shortly"
        case .recordUnsaved:
            return "its record cannot be saved (disk full?): signs in again once it can"
        case .whenAwake:
            return "signs in again once the Mac is awake"
        case .quietHoursUntil(let date):
            return "signs in again at \(Self.clock(date, now: now, calendar: calendar)) (quiet hours)"
        case .nextTry(let date, let reason):
            let time = Self.clock(date, now: now, calendar: calendar)
            switch reason {
            case .pushUnanswered?:
                return "Duo push not answered, next try \(time)"
            case .noConnection?:
                return "could not connect, next try \(time)"
            case .failedAfterApproval?:
                return "sign-in failed after Duo approval, next try \(time)"
            case nil:
                return "next try \(time)"
            }
        case .waiting(.attemptsUsedUp):
            return "sign in to continue"
        case .waiting(let reason):
            return "waiting for you: \(reason.phrase)"
        }
    }

    /// "14:35" within the next day, "Tue 08:00" beyond it, in the locale's
    /// own clock ("08:00" on a 24-hour Mac, "8:00 AM" on a 12-hour one).
    static func clock(_ date: Date, now: Date, calendar: Calendar) -> String {
        let template = date.timeIntervalSince(now) < 20 * 3600 ? "jmm" : "EEEjmm"
        return clockFormatter(template: template, calendar: calendar).string(from: date)
    }

    static func clockFormatter(template: String, calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = calendar.locale ?? .autoupdatingCurrent
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }
}

// MARK: - Armed

/// Whether "Also while I'm away" can really sign in with nobody at the Mac:
/// the mode on, a saved password that was not rejected, the Keychain
/// letting the app read it without a prompt, and sharing on. Shown in the
/// session bar and Settings > Sessions, in the menu bar, in `hpc-session status`, and once per
/// launch as a notification when something is missing.
enum AutoConnectReadiness: Equatable, Sendable {
    enum Missing: String, Equatable, Hashable, CaseIterable, Sendable {
        /// The silent Keychain check has not answered yet.
        case checkingKeychain
        /// Reading the saved password would need the access prompt.
        case keychainAccess
        case noSavedPassword
        case passwordRejected
        case sharingOff

        var text: String {
            switch self {
            case .checkingKeychain:
                return "checking Keychain access"
            case .keychainAccess:
                return "allow Keychain access once"
            case .noSavedPassword:
                return "save your password in Keychain"
            case .passwordRejected:
                return "the saved password was rejected"
            case .sharingOff:
                return "turn sharing on"
            }
        }
    }

    case off
    case armed
    case notReady([Missing])

    var isArmed: Bool {
        self == .armed
    }

    var missing: [Missing] {
        if case .notReady(let missing) = self {
            return missing
        }
        return []
    }

    /// "armed", "off", or "not ready: allow Keychain access once".
    var text: String {
        switch self {
        case .off:
            return "off"
        case .armed:
            return "armed"
        case .notReady(let missing):
            return "not ready: " + missing.map(\.text).joined(separator: ", ")
        }
    }

    /// `keychain`: the last silent read (nil before it answered).
    static func make(
        awayModeOn: Bool,
        savedPassword: AutoReconnectPolicy.Context.SavedPassword,
        keychain: KeychainSilentRead?,
        keychainNeedsUser: Bool,
        sharing: Bool
    ) -> AutoConnectReadiness {
        guard awayModeOn else {
            return .off
        }
        var missing: [Missing] = []
        switch savedPassword {
        case .missing:
            missing.append(.noSavedPassword)
        case .rejected:
            missing.append(.passwordRejected)
        case .usable:
            switch keychain {
            case nil:
                missing.append(.checkingKeychain)
            case .readable?:
                if keychainNeedsUser {
                    missing.append(.keychainAccess)
                }
            case .needsUser?, .failed?:
                missing.append(.keychainAccess)
            case .notFound?:
                missing.append(.noSavedPassword)
            }
        }
        if !sharing {
            missing.append(.sharingOff)
        }
        return missing.isEmpty ? .armed : .notReady(missing)
    }
}
