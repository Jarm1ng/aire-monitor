import HPCCore
import SwiftUI

// Cancelling a job: one confirmation for every place that offers it (the
// list's context menu, the inspector), worded exactly as the job sheet
// worded it, and the outcome kept per job so the row and the inspector
// both show it.

/// The outcome of the last cancel of a job, kept until the job leaves the
/// queue.
enum JobCancelStatus: Equatable, Sendable {
    /// scancel is on its way (at most the 30 s command timeout).
    case cancelling
    /// scancel returned; the job leaves the list at the next refresh.
    case sent
    case failed(String)
}

/// Every word of the cancel confirmation. A pending array remainder is
/// cancelled with `scancel --state=PENDING <array id>`, which leaves its
/// running tasks alone, and the dialog says so.
struct JobCancelWording: Equatable, Sendable {
    let job: Job
    let clusterName: String
    /// Running tasks of the same array (named in a remainder's dialog).
    let runningSiblings: [Job]

    /// The array id `scancel --state=PENDING` targets for a remainder.
    var arrayID: String {
        job.arrayJobID.map(String.init) ?? job.jobId
    }

    /// The confirm button and the action's title.
    var actionTitle: String {
        job.isArrayRemainder ? "Cancel queued tasks" : "Cancel job"
    }

    /// The menu item: title case, with the ellipsis of an action that asks
    /// first.
    var menuTitle: String {
        job.isArrayRemainder ? "Cancel Queued Tasks…" : "Cancel Job…"
    }

    var keepTitle: String {
        job.isArrayRemainder ? "Keep tasks" : "Keep job"
    }

    var title: String {
        if job.isArrayRemainder {
            return "Cancel the queued tasks of \(clusterName) array \(arrayID)?"
        }
        return "Cancel \(clusterName) job \(job.jobId)?"
    }

    var message: String {
        if job.isArrayRemainder {
            let tasks = pluralized(job.taskMultiplicity, "pending task")
            let running: String
            if runningSiblings.isEmpty {
                running = "Tasks that are already running keep running."
            } else {
                running = "Running tasks (\(Self.list(runningSiblings, limit: 4))) keep running."
            }
            return "Cancels the \(tasks) of array \(arrayID) (\(job.displayJobID)). \(running) This runs scancel --state=PENDING \(arrayID) on \(clusterName) only."
        }
        return "Cancel job \(job.jobId) \(job.name)? This runs scancel on \(clusterName) only."
    }

    var help: String {
        if job.isArrayRemainder {
            return "Run scancel --state=PENDING \(arrayID) on \(clusterName): cancels only the tasks still queued"
        }
        return "Run scancel \(job.jobId) on \(clusterName)"
    }

    var accessibilityHint: String {
        job.isArrayRemainder
            ? "Cancels the queued tasks of this array on \(clusterName) after confirmation; running tasks keep running"
            : "Cancels this job on \(clusterName) after confirmation"
    }

    /// What the row and the inspector say about the last cancel.
    static func statusText(_ status: JobCancelStatus, clusterName: String) -> String {
        switch status {
        case .cancelling:
            return "Cancelling…"
        case .sent:
            return "scancel sent to \(clusterName) — the job list refreshes shortly"
        case .failed(let message):
            return message
        }
    }

    /// "8248307_0, 8248307_1 and 3 more".
    static func list(_ jobs: [Job], limit: Int) -> String {
        let names = jobs.prefix(limit).map(\.jobId)
        let extra = jobs.count - names.count
        return names.joined(separator: ", ") + (extra > 0 ? " and \(extra) more" : "")
    }
}

/// Whether a cancel may be sent now. Decided when the confirmation opens and
/// again when it is confirmed, as the job sheet did: scancel only ever runs
/// for a job the cluster's current queue still lists.
enum JobCancelGate: Equatable, Sendable {
    case send
    /// A cancel of this job is on its way already.
    case alreadyCancelling
    /// The job left the queue (or there is no queue to look at): nothing
    /// is sent.
    case gone

    /// `listed` is the cluster's current jobs; `status` the job's last
    /// cancel, if any.
    static func decide(_ job: Job, listed: [Job], status: JobCancelStatus?) -> JobCancelGate {
        if status == .cancelling {
            return .alreadyCancelling
        }
        return listed.contains { $0.jobId == job.jobId } ? .send : .gone
    }

    static func goneMessage(_ job: Job) -> String {
        "Job \(job.jobId) is no longer in the queue; nothing was sent."
    }
}

/// The window's one cancel confirmation. Any surface asks (`ask`), the
/// window shows the alert, and the outcome lands on the job's cluster
/// (`ClusterDashboardState.cancelStatus`).
@MainActor
final class JobCancelFlow: ObservableObject {
    struct Request: Identifiable {
        let id = UUID()
        let session: ClusterSession
        let wording: JobCancelWording
    }

    @Published var request: Request?

    /// Asks before cancelling `job` on `session`'s cluster; nothing while a
    /// cancel of it is already on its way, or once it has left the queue.
    func ask(_ job: Job, on session: ClusterSession) {
        let jobs = session.snapshot?.jobs ?? []
        guard JobCancelGate.decide(job, listed: jobs, status: session.dashboard.cancelStatus[job.jobId]) == .send else {
            return
        }
        request = Request(
            session: session,
            wording: JobCancelWording(
                job: job,
                clusterName: session.displayName,
                runningSiblings: JobsDashboard.runningSiblings(of: job, in: jobs)
            )
        )
    }

    func confirm(_ request: Request) {
        self.request = nil
        let session = request.session
        let job = request.wording.job
        let dashboard = session.dashboard
        // The queue can change while the dialog is up: look again, and send
        // nothing for a job that has left it.
        switch JobCancelGate.decide(job, listed: session.snapshot?.jobs ?? [], status: dashboard.cancelStatus[job.jobId]) {
        case .send:
            break
        case .alreadyCancelling:
            return
        case .gone:
            dashboard.cancelStatus[job.jobId] = .failed(JobCancelGate.goneMessage(job))
            return
        }
        dashboard.cancelStatus[job.jobId] = .cancelling
        Task { @MainActor in
            do {
                try await session.cancelJob(job)
                dashboard.cancelStatus[job.jobId] = .sent
            } catch {
                dashboard.cancelStatus[job.jobId] = .failed(error.localizedDescription)
            }
        }
    }
}

private struct JobCancelFlowKey: EnvironmentKey {
    static let defaultValue: JobCancelFlow? = nil
}

extension EnvironmentValues {
    /// The window's cancel confirmation (`JobCancelFlow`); nil outside the
    /// dashboard window, where nothing offers to cancel.
    var jobCancelFlow: JobCancelFlow? {
        get { self[JobCancelFlowKey.self] }
        set { self[JobCancelFlowKey.self] = newValue }
    }
}

extension View {
    /// The cancel confirmation `flow` asks for, as the job sheet asked it.
    func jobCancelConfirmation(_ flow: JobCancelFlow) -> some View {
        modifier(JobCancelConfirmation(flow: flow))
    }
}

private struct JobCancelConfirmation: ViewModifier {
    @ObservedObject var flow: JobCancelFlow

    func body(content: Content) -> some View {
        let request = flow.request
        content.alert(
            request?.wording.title ?? "",
            isPresented: Binding(
                get: { flow.request != nil },
                set: { if !$0 { flow.request = nil } }
            ),
            presenting: request
        ) { request in
            Button(request.wording.keepTitle, role: .cancel) {}
            Button(request.wording.actionTitle, role: .destructive) {
                flow.confirm(request)
            }
        } message: { request in
            Text(request.wording.message)
        }
    }
}
