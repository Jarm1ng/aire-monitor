import Foundation
import Testing
@testable import AIREMonitorApp

/// "Proven gone": what an automatic sign-in and the master watch may treat
/// as a master that is no longer there. A check that merely failed proves
/// nothing (a broken ~/.ssh/config fails every check while the masters are
/// fine), so only ssh's own "nothing listens on the socket" words, with no
/// process left that is the socket's master, count.
@Suite("Proven gone")
struct MasterStateTests {
    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test("Only ssh's own socket error, or no socket at all, says nothing listens")
    func nothingListens() {
        let socket = "/tmp/ctl/a.sock"
        let gone = [
            "Control socket connect(\(socket)): No such file or directory\r",
            "Control socket connect(\(socket)): Connection refused\r",
            // ssh cuts the path at 100 characters.
            "Control socket connect(/tmp/a-very-long-directory/that-ssh-truncates): Connection refused",
        ]
        for output in gone {
            #expect(MonitorService.checkSaysNothingListens(output: output, exitCode: 255, socketPresent: true), "\(output)")
        }
        let notProof = [
            "/home/u/.ssh/config: line 3: Bad configuration option: controlpersistt\n/home/u/.ssh/config: terminating, 1 bad configuration options",
            "Bad owner or permissions on /home/u/.ssh/config",
            "Control socket connect(\(socket)): Permission denied",
            "mux_client_hello_exchange: read packet failed",
            "",
        ]
        for output in notProof {
            #expect(!MonitorService.checkSaysNothingListens(output: output, exitCode: 255, socketPresent: true), "\(output)")
        }
        // No socket file: nothing can listen there, whatever ssh said, as
        // long as ssh itself ran to its end and failed.
        #expect(MonitorService.checkSaysNothingListens(output: "", exitCode: 255, socketPresent: false))
        #expect(MonitorService.checkSaysNothingListens(output: notProof[0], exitCode: 255, socketPresent: false))
        // Not ssh's own failure (a timeout, a signal, a missing binary).
        for exitCode: Int32 in [0, 1, 124, 127, 142] {
            #expect(!MonitorService.checkSaysNothingListens(output: gone[0], exitCode: exitCode, socketPresent: true))
            #expect(!MonitorService.checkSaysNothingListens(output: "", exitCode: exitCode, socketPresent: false))
        }
    }

    @Test("A failed check is summed up by its first line")
    func failureSummary() {
        #expect(MonitorService.checkFailureSummary("\n  line one  \nline two", exitCode: 255) == "line one")
        #expect(MonitorService.checkFailureSummary(" \n", exitCode: 255) == "the check failed with exit 255")
        #expect(MonitorService.checkFailureSummary(String(repeating: "x", count: 500), exitCode: 255).count == 200)
    }

    @Test("Anything at the socket path counts as present, a dangling link included")
    func pathPresent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hpc-proven-gone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("link.sock").path
        #expect(!MonitorService.pathPresent(link))
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: directory.appendingPathComponent("nowhere").path)
        #expect(MonitorService.pathPresent(link))
    }

    @Test("The process look uses the scripts' rule: none is gone, a master-shaped process is not, no script cannot tell")
    func processLook() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hpc-proven-gone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let common = Self.repositoryRoot.appendingPathComponent(MonitorService.sshCommonScript).path
        let socket = directory.appendingPathComponent("m.sock").path
        let service = MonitorService()

        #expect(await service.masterProcessState(commonScript: common, controlPath: socket, currentDirectory: directory.path) == .gone)

        // A process titled the way a detached OpenSSH master is.
        let standIn = Process()
        standIn.executableURL = URL(fileURLWithPath: "/bin/zsh")
        standIn.arguments = ["-f", "-c", #"exec -a "ssh: $1 [mux]" /bin/sleep 60"#, "stand-in", socket]
        try standIn.run()
        defer { standIn.terminate() }
        try await waitForTitle(of: standIn.processIdentifier, prefix: "ssh: ")
        guard case .unknown(let reason) = await service.masterProcessState(commonScript: common, controlPath: socket, currentDirectory: directory.path) else {
            Issue.record("a live master-shaped process must not read as gone")
            return
        }
        #expect(reason.contains("still runs"))
        // Another socket's master is not this one's.
        #expect(await service.masterProcessState(commonScript: common, controlPath: socket + ".other", currentDirectory: directory.path) == .gone)

        let missing = directory.appendingPathComponent("missing.zsh").path
        if case .unknown = await service.masterProcessState(commonScript: missing, controlPath: socket, currentDirectory: directory.path) {} else {
            Issue.record("without the rule, nothing is proven")
        }
        let empty = directory.appendingPathComponent("empty.zsh").path
        try "".write(toFile: empty, atomically: true, encoding: .utf8)
        if case .unknown = await service.masterProcessState(commonScript: empty, controlPath: socket, currentDirectory: directory.path) {} else {
            Issue.record("an older file without the function proves nothing")
        }
    }

    /// Waits until `ps` shows the process under its new title.
    private func waitForTitle(of pid: pid_t, prefix: String) async throws {
        for _ in 0..<200 {
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-p", String(pid), "-o", "command="]
            let pipe = Pipe()
            ps.standardOutput = pipe
            try ps.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            if String(decoding: data, as: UTF8.self).hasPrefix(prefix) {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("the stand-in never took its title")
    }

    @Test("Exit 5 of an automatic sign-in that could not check the old session says so, on both legs")
    func uncheckedExitFive() {
        let target = "The existing AIRE session could not be checked (/home/u/.ssh/config: line 3: Bad configuration option: controlpersistt), so it was left running: nothing on it was closed and no password was sent. An unattended sign-in replaces a session only once it is proven gone."
        let error = MonitorService.loginError(target, exitCode: MonitorService.existingSessionUnresponsiveExitCode, clusterName: "AIRE")
        guard case .existingSessionUnchecked(let message) = error else {
            Issue.record("expected existingSessionUnchecked, got \(error)")
            return
        }
        #expect(message.hasPrefix("The existing AIRE session could not be checked, so it was left running."))
        #expect(message.contains("nothing on it was closed and no password was sent"))
        #expect(!message.contains("Reconnect"))
        #expect(message.hasSuffix("Raw SSH output:\n\(target)"))
        #expect(DuoPush.inferred(from: error, sawDuoPrompt: false) == DuoPush.none)

        let jumpUnchecked = "The shared rash.leeds.ac.uk session could not be checked, so it was left running: nothing was closed and no password was sent, because other clusters may use it."
        guard case .jumpHostFailed(let jumpMessage) = MonitorService.loginError(jumpUnchecked, exitCode: 5, clusterName: "rash.leeds.ac.uk (jump host)", isJumpLeg: true) else {
            Issue.record("the jump leg's exit 5 stops the queue as jumpHostFailed")
            return
        }
        #expect(jumpMessage.hasPrefix("The shared rash.leeds.ac.uk (jump host) session could not be checked on this Mac, so it was left running"))
        #expect(jumpMessage.contains("nothing was closed and no password was sent"))

        let jumpAnswers = "The shared rash.leeds.ac.uk session answers on this Mac but did not pass traffic; it was left running because other clusters may use it."
        guard case .jumpHostFailed(let answersMessage) = MonitorService.loginError(jumpAnswers, exitCode: 5, clusterName: "rash.leeds.ac.uk (jump host)", isJumpLeg: true) else {
            Issue.record("the jump leg's exit 5 stops the queue as jumpHostFailed")
            return
        }
        #expect(answersMessage.hasPrefix("The shared rash.leeds.ac.uk (jump host) session still answers on this Mac but did not pass traffic"))
    }
}

/// The master watch hears a master's exit through kqueue. Only that exit,
/// or a check that proves the master gone, drops the session: a check that
/// cannot tell never does. A real short-lived process stands in for the
/// master, so the kernel event is the real one.
@MainActor
@Suite("Master watch", .serialized)
struct MasterWatchTests {
    private func standIn() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        return process
    }

    /// A live session whose master the watch follows; `armed` is what the
    /// check right after arming the watch finds.
    private func liveSession(master: Process, armed: MasterState) async throws -> SessionHarness {
        let harness = try SessionHarness()
        harness.backend.setMasterPID(master.processIdentifier)
        harness.backend.setMasterState(armed)
        try await harness.startAndSettle()
        try await waitUntil("the check after arming") { harness.backend.masterChecks >= 1 }
        await settle()
        return harness
    }

    @Test("A check that cannot tell, right after arming, is no drop")
    func armingCheckCannotTell() async throws {
        let master = try standIn()
        defer { master.terminate() }
        let harness = try await liveSession(master: master, armed: .unknown("the check did not answer within 5 s"))
        #expect(harness.session.isLoggedIn)
        #expect(harness.session.droppedAt == nil)
    }

    @Test("A master proven gone right after arming drops the session")
    func armingCheckProvenGone() async throws {
        let master = try standIn()
        defer { master.terminate() }
        let harness = try SessionHarness()
        harness.backend.setMasterPID(master.processIdentifier)
        harness.backend.setMasterState(.gone)
        try await harness.startAndSettle()
        try await waitUntil("the drop") { !harness.session.isLoggedIn }
        #expect(harness.session.droppedAt != nil)
        #expect(harness.session.lastFailureWasMissingMaster)
    }

    @Test("The master's exit drops the session even when the check then cannot tell")
    func exitIsProof() async throws {
        let master = try standIn()
        defer { master.terminate() }
        let harness = try await liveSession(master: master, armed: .answers)
        #expect(harness.session.isLoggedIn)
        harness.backend.setMasterState(.unknown("the check did not answer within 5 s"))
        master.terminate()
        try await waitUntil("the drop") { !harness.session.isLoggedIn }
        #expect(harness.session.droppedAt != nil)
    }

    @Test("After the master's exit, a new master answering on the socket keeps the session")
    func newMasterAnswers() async throws {
        let master = try standIn()
        defer { master.terminate() }
        let harness = try await liveSession(master: master, armed: .answers)
        master.terminate()
        try await waitUntil("the check after the exit") { harness.backend.masterChecks >= 2 }
        await settle()
        #expect(harness.session.isLoggedIn)
        #expect(harness.session.droppedAt == nil)
    }
}
