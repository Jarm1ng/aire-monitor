import AppKit
import Foundation
import HPCCore
import SwiftUI
import Testing
@testable import AIREMonitorApp

// What a refresh re-renders, counted (`RenderCounter`, debug builds). Each
// page is hosted as the window hosts it and handed, as a refresh would, a
// snapshot with the same figures and a later time, then one in which a
// single running job's elapsed time has moved on a minute.

@MainActor
@Suite(
    "Rendering per refresh",
    .serialized,
    .enabled(if: LayoutHost.windowServerAvailable, "needs a logged-in macOS session (a window server)")
)
struct RenderingCostTests {
    private static let start = Date(timeIntervalSince1970: 1_791_892_200)

    private func makeModel() -> AppModel {
        PreviewModels.model(snapshot: { id in
            CoreFixtures.snapshot(for: id).map { PreviewModels.restamped($0, at: Self.start) }
        }) { session, snapshot in
            session.installPreviewState(
                snapshot: snapshot,
                history: snapshot.map { PreviewModels.history(from: $0) } ?? [],
                isLoggedIn: snapshot != nil,
                statusMessage: "Last refresh 12:00:00"
            )
        }
    }

    /// A refresh: the new snapshot, the same history, and the status line
    /// naming the refresh's time, as the session's own refresh sets them.
    /// Waits until `follower`, a view that must follow the refresh, has
    /// rendered (a slow machine renders late), then a little longer.
    private func refresh(_ session: ClusterSession, with snapshot: ClusterSnapshot, follower: String) {
        let before = RenderCounter.count(follower)
        session.installPreviewState(
            snapshot: snapshot,
            history: session.history,
            isLoggedIn: true,
            statusMessage: "Last refresh \(snapshot.collectedAt)"
        )
        let deadline = Date().addingTimeInterval(3)
        while RenderCounter.count(follower) == before, Date() < deadline {
            PerformanceSoakTests.spinRunLoop(0.05)
        }
        PerformanceSoakTests.spinRunLoop(0.3)
    }

    /// The same figures `seconds` later.
    private func later(_ snapshot: ClusterSnapshot, by seconds: TimeInterval) -> ClusterSnapshot {
        PreviewModels.restamped(snapshot, at: Self.start.addingTimeInterval(seconds))
    }

    /// `snapshot` with its first running job's elapsed time a minute on;
    /// nothing else changes, its time included, so no other row's end
    /// moves.
    private func oneJobMoved(_ snapshot: ClusterSnapshot) throws -> ClusterSnapshot {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        var jobs = try #require(json["jobs"] as? [[String: Any]])
        let index = try #require(jobs.firstIndex { ($0["state"] as? String) == "RUNNING" })
        let elapsed = try #require(slurmElapsedSeconds(jobs[index]["elapsed"] as? String ?? "")) + 60
        jobs[index]["elapsed"] = String(format: "%d:%02d:%02d", elapsed / 3600, elapsed / 60 % 60, elapsed % 60)
        json["jobs"] = jobs
        return try JSONDecoder().decode(ClusterSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func host<V: View>(_ view: V) -> (window: NSWindow, view: NSHostingView<some View>) {
        let hosted = LayoutHost.host(view, size: CGSize(width: 1100, height: 900), settle: 0.5)
        PerformanceSoakTests.spinRunLoop(0.3)
        return hosted
    }

    @Test("Jobs: the same jobs render nothing but what follows the refresh; one job's minute re-renders its row")
    func jobs() throws {
        let model = makeModel()
        let session = try #require(model.session(for: .calder))
        model.selection = .cluster(session.id)
        session.dashboard.selectedTab = .jobs
        let hosted = host(ClusterDashboardView(model: model, session: session))
        defer { hosted.window.orderOut(nil) }
        let snapshot = try #require(session.snapshot)

        RenderCounter.reset()
        refresh(session, with: later(snapshot, by: 10), follower: "JobsPageTop")
        #expect(RenderCounter.count("JobsDashboard") == 0)
        #expect(RenderCounter.count("JobListRows") == 0)
        #expect(RenderCounter.count("JobListRowView") == 0)
        // The summary line and the queue chart follow the refresh.
        #expect(RenderCounter.count("JobsPageTop") >= 1)

        let current = try #require(session.snapshot)
        RenderCounter.reset()
        refresh(session, with: try oneJobMoved(current), follower: "JobListRowView")
        #expect(RenderCounter.count("JobListRowView") == 1)
        #expect(RenderCounter.count("JobsDashboard") == 1)
        #expect(RenderCounter.count("JobListRows") == 1)
    }

    @Test("Capacity: the same figures render no page, row or cell")
    func capacity() throws {
        let model = makeModel()
        let session = try #require(model.session(for: .calder))
        model.selection = .cluster(session.id)
        session.dashboard.selectedTab = .capacity
        let hosted = host(ClusterDashboardView(model: model, session: session))
        defer { hosted.window.orderOut(nil) }
        let snapshot = try #require(session.snapshot)

        RenderCounter.reset()
        refresh(session, with: later(snapshot, by: 10), follower: "SessionHistoryChart")
        for view in ["CapacityDashboard", "CapacityStartSection", "CapacityStartRowView", "CapacityNodeMapSection", "NodeCellView", "CapacityGPUSection", "CapacityUnavailableSection"] {
            #expect(RenderCounter.count(view) == 0, "\(view)")
        }
    }

    @Test("Storage: the same figures render no page or block")
    func storage() throws {
        let model = makeModel()
        let session = try #require(model.session(for: .aire))
        model.selection = .cluster(session.id)
        session.dashboard.selectedTab = .storage
        let hosted = host(ClusterDashboardView(model: model, session: session))
        defer { hosted.window.orderOut(nil) }
        let snapshot = try #require(session.snapshot)

        RenderCounter.reset()
        refresh(session, with: later(snapshot, by: 10), follower: "SessionHistoryChart")
        #expect(RenderCounter.count("StorageDashboard") == 0)
        #expect(RenderCounter.count("StorageCard") == 0)
    }

    @Test("Overview: the same figures render no page, job row or block body")
    func overview() throws {
        let model = makeModel()
        model.selection = .overview
        let hosted = host(OverviewDashboard(model: model))
        defer { hosted.window.orderOut(nil) }
        let session = try #require(model.session(for: .calder))
        let snapshot = try #require(session.snapshot)
        // Once to settle: the job list's width arrives a layout pass after
        // the first.
        refresh(session, with: later(snapshot, by: 5), follower: "OverviewDashboard")

        RenderCounter.reset()
        refresh(session, with: later(snapshot, by: 10), follower: "OverviewDashboard")
        for view in ["OverviewPage", "JobListRows", "JobListRowView", "OverviewAttentionRowView", "OverviewClusterBlockBody"] {
            #expect(RenderCounter.count(view) == 0, "\(view)")
        }
        // The observer and the block hosts follow the refresh.
        #expect(RenderCounter.count("OverviewDashboard") >= 1)
    }
}
