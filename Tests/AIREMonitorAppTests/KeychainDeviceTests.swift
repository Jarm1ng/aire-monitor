import Foundation
import Testing
@testable import AIREMonitorApp

/// On this Mac only, and only when asked (`HPC_KEYCHAIN_DEVICE_TEST=1`; never
/// in CI): the read an automatic sign-in makes with nobody at the Mac must
/// never show the Keychain access prompt. A throwaway item whose access list
/// trusts no application (`security add-generic-password -T ""`) would need
/// one, so the read must answer "needs the user" at once. Each test uses its
/// own throwaway service name and deletes its item; the app's own item is
/// never touched.
///
///     HPC_KEYCHAIN_DEVICE_TEST=1 Tests/AIREMonitorAppTests/run_tests.sh --filter KeychainDeviceTests
@Suite(
    "Keychain on this Mac (opt-in)",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["HPC_KEYCHAIN_DEVICE_TEST"] == "1")
)
struct KeychainDeviceTests {
    private let service = "LeedsHPCMonitor.DeviceTest.\(UUID().uuidString)"
    private let account = "throwaway"

    @Test("A read that may not prompt answers 'needs the user' at once for an item that would prompt")
    func noPromptForUntrustedItem() throws {
        try #require(KeychainPasswordStore.canSwitchOffUserInteraction, "without the switch nothing is read at all")
        try security(["add-generic-password", "-s", service, "-a", account, "-w", "throwaway-\(UUID().uuidString)", "-T", ""])
        defer { try? security(["delete-generic-password", "-s", service, "-a", account]) }
        let started = Date()
        let result = read(allowingUI: false, deadline: 5)
        let elapsed = Date().timeIntervalSince(started)
        #expect(result == Result<String?, KeychainError>.failure(.needsUser))
        #expect(elapsed < 2, "took \(elapsed) s: a prompt may be on screen")
    }

    @Test("An item this process created reads fine with the prompt switched off (positive control)")
    func trustedItemReads() throws {
        try #require(KeychainPasswordStore.canSwitchOffUserInteraction)
        let secret = "throwaway-\(UUID().uuidString)"
        try KeychainPasswordStore.save(secret, account: account, service: service)
        defer { try? KeychainPasswordStore.delete(account: account, service: service) }
        #expect(read(allowingUI: false, deadline: 5) == Result<String?, KeychainError>.success(secret))
        #expect(KeychainPasswordStore.exists(account: account, service: service))
    }

    @Test("The armed probe never prompts: 'needs the user' at once for an item that would prompt")
    func probeNeverPrompts() throws {
        try #require(KeychainPasswordStore.canSwitchOffUserInteraction, "without the switch nothing is read at all")
        try security(["add-generic-password", "-s", service, "-a", account, "-w", "throwaway-\(UUID().uuidString)", "-T", ""])
        defer { try? security(["delete-generic-password", "-s", service, "-a", account]) }
        let started = Date()
        let result = probe(deadline: 5)
        let elapsed = Date().timeIntervalSince(started)
        #expect(result == .needsUser)
        #expect(elapsed < 2, "took \(elapsed) s: a prompt may be on screen")
    }

    @Test("The armed probe reads an item this process created, and finds none where there is none")
    func probeReadsTrustedItem() throws {
        try #require(KeychainPasswordStore.canSwitchOffUserInteraction)
        #expect(probe(deadline: 5) == .notFound)
        try KeychainPasswordStore.save("throwaway-\(UUID().uuidString)", account: account, service: service)
        defer { try? KeychainPasswordStore.delete(account: account, service: service) }
        #expect(probe(deadline: 5) == .readable)
    }

    /// The probe on a thread of its own, given up after `deadline`.
    private func probe(deadline: TimeInterval) -> KeychainSilentRead? {
        let done = DispatchSemaphore(value: 0)
        let box = ProbeBox()
        let service = self.service
        let account = self.account
        Thread.detachNewThread {
            box.set(KeychainPasswordStore.probe(account: account, service: service))
            done.signal()
        }
        guard done.wait(timeout: .now() + deadline) == .success else {
            Issue.record("the probe did not return within \(deadline) s: a Keychain prompt is probably on screen")
            return nil
        }
        return box.value
    }

    /// The read on a thread of its own, given up after `deadline`: a read
    /// stuck behind a prompt would never return by itself.
    private func read(allowingUI: Bool, deadline: TimeInterval) -> Result<String?, KeychainError>? {
        let done = DispatchSemaphore(value: 0)
        let box = ReadBox()
        let service = self.service
        let account = self.account
        Thread.detachNewThread {
            box.set(KeychainPasswordStore.load(account: account, allowingUI: allowingUI, service: service))
            done.signal()
        }
        guard done.wait(timeout: .now() + deadline) == .success else {
            Issue.record("the read did not return within \(deadline) s: a Keychain prompt is probably on screen")
            return nil
        }
        return box.value
    }

    private func security(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SecurityToolFailure(command: arguments.first ?? "", status: process.terminationStatus)
        }
    }
}

private struct SecurityToolFailure: Error {
    let command: String
    let status: Int32
}

private final class ReadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<String?, KeychainError>?

    func set(_ value: Result<String?, KeychainError>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    var value: Result<String?, KeychainError>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

private final class ProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: KeychainSilentRead?

    func set(_ value: KeychainSilentRead) {
        lock.lock()
        result = value
        lock.unlock()
    }

    var value: KeychainSilentRead? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}
