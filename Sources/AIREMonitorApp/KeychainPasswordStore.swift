import HPCCore
import Foundation
import Security

/// The university password in the login Keychain (generic password,
/// service "AIREMonitor.AIREPassword", kept from the single-cluster release
/// so existing items are still found).
///
/// Every call is a synchronous Security framework round trip that can block
/// for as long as a SecurityAgent prompt stays open, so the app only calls
/// these off the main actor (AppModel resolves passwords in a detached
/// task).
///
/// Why macOS may ask "Leeds HPC Monitor wants to use your confidential
/// information": the items are legacy file-keychain items whose access list
/// trusts the creating app's designated requirement. A locally built bundle
/// that is only ad-hoc signed has a designated requirement equal to its
/// cdhash, which changes on every rebuild, so the first read after each
/// rebuild prompts. "Always Allow" lasts until the next rebuild. Signing the
/// bundle with a stable identity (scripts/build_bundle.sh honours
/// HPC_CODESIGN_IDENTITY) keeps the requirement — and the grant — stable.
/// Denying the prompt is reported as `.accessDenied`, never as "no saved
/// password". Such a prompt belongs to SecurityAgent, not to the app: it
/// stays on screen even after the read that raised it gave up or the app
/// quit, until someone answers it.
///
/// One call at a time (`serial`): a read that must not prompt switches user
/// interaction off for the whole process while it runs, so no other call
/// may run meanwhile — an attended read would fail instead of asking, and
/// a read without the switch could prompt.
enum KeychainPasswordStore {
    static let service = "AIREMonitor.AIREPassword"

    /// `.success(nil)` only when no item exists; a denied or cancelled
    /// access prompt is `.failure(.accessDenied)`.
    ///
    /// `allowingUI: false` (an automatic sign-in while nobody may be at the
    /// Mac) can never show the access prompt. `kSecUseAuthenticationUI` does
    /// not stop it for these file-keychain items (the read blocks with the
    /// prompt on screen), so user interaction is switched off for the
    /// process while the read runs (`SecKeychainSetUserInteractionAllowed`).
    /// When the item's access list would need the prompt, the read then
    /// fails at once with `.needsUser`. If that switch cannot be found or
    /// set, nothing is read at all (`.needsUser` too).
    ///
    /// `service` is for tests against a throwaway item only.
    static func load(account: String, allowingUI: Bool = true, service: String = KeychainPasswordStore.service) -> Result<String?, KeychainError> {
        serial.wait()
        defer { serial.signal() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status: OSStatus
        if allowingUI {
            status = SecItemCopyMatching(query as CFDictionary, &item)
        } else {
            guard let read = withoutUserInteraction({ SecItemCopyMatching(query as CFDictionary, &item) }) else {
                return .failure(.needsUser)
            }
            status = read
        }
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
                return .failure(.undecodable)
            }
            return .success(password)
        case errSecItemNotFound:
            return .success(nil)
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            // Without the prompt nobody could have answered or cancelled
            // one: the access list wants one (or the keychain is locked).
            return .failure(allowingUI ? .accessDenied(status) : .needsUser)
        default:
            return .failure(.status(status))
        }
    }

    static func save(_ password: String, account: String, service: String = KeychainPasswordStore.service) throws {
        serial.wait()
        defer { serial.signal() }
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        // Include the accessibility class on update too, so items created
        // before this policy existed converge on every save.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        guard updateStatus == errSecItemNotFound else {
            throw KeychainError(status: updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError(status: addStatus)
        }
    }

    static func delete(account: String, service: String = KeychainPasswordStore.service) throws {
        serial.wait()
        defer { serial.signal() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    /// Existence only (no data returned), which never triggers the access
    /// prompt — so it can say "saved" while a read would still be denied.
    static func exists(account: String, service: String = KeychainPasswordStore.service) -> Bool {
        serial.wait()
        defer { serial.signal() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    /// Whether the saved password can be read with nobody there to answer a
    /// prompt — what "armed" needs. It is the very read an automatic sign-in
    /// makes without the prompt (`load(allowingUI: false)`: user interaction
    /// switched off for the process, so no prompt can appear). The password
    /// read is dropped at once and never logged or kept.
    static func probe(account: String, service: String = KeychainPasswordStore.service) -> KeychainSilentRead {
        switch load(account: account, allowingUI: false, service: service) {
        case .success(.some):
            return .readable
        case .success(nil):
            return .notFound
        case .failure(.needsUser), .failure(.accessDenied):
            return .needsUser
        case .failure(let error):
            return .failed(error.localizedDescription)
        }
    }

    /// Every Keychain call of the app, one at a time.
    private static let serial = DispatchSemaphore(value: 1)

    /// Runs `body` with user interaction switched off for the process, and
    /// switches it back on (to what it was) right after. Returns nil, without
    /// running `body`, when the switch cannot be found or set: nothing may
    /// then be read that could prompt. Callers hold `serial`.
    private static func withoutUserInteraction(_ body: () -> OSStatus) -> OSStatus? {
        guard let get = interactionGetter, let set = interactionSetter else {
            return nil
        }
        var previous: DarwinBoolean = true
        if get(&previous) != errSecSuccess {
            previous = true
        }
        guard set(false) == errSecSuccess else {
            _ = set(previous)
            return nil
        }
        defer { _ = set(previous) }
        return body()
    }

    /// Whether the no-prompt switch is there at all (the on-device test
    /// checks it before it reads anything).
    static var canSwitchOffUserInteraction: Bool {
        interactionGetter != nil && interactionSetter != nil
    }

    // SecKeychain{Get,Set}UserInteractionAllowed are deprecated along with
    // the rest of SecKeychain but still the switch file-keychain items obey.
    // Looked up at run time so the build carries no deprecation warning.
    private typealias GetInteraction = @convention(c) (UnsafeMutablePointer<DarwinBoolean>) -> OSStatus
    private typealias SetInteraction = @convention(c) (DarwinBoolean) -> OSStatus

    private static var interactionGetter: GetInteraction? {
        symbol("SecKeychainGetUserInteractionAllowed").map { unsafeBitCast($0, to: GetInteraction.self) }
    }

    private static var interactionSetter: SetInteraction? {
        symbol("SecKeychainSetUserInteractionAllowed").map { unsafeBitCast($0, to: SetInteraction.self) }
    }

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle = dlopen(nil, RTLD_LAZY) else {
            return nil
        }
        return dlsym(handle, name)
    }
}

/// What a silent read of the saved password found (never the password).
enum KeychainSilentRead: Equatable, Sendable {
    case readable
    /// Reading it would need the access prompt (after a rebuild, say, or
    /// after "Allow" rather than "Always Allow").
    case needsUser
    case notFound
    case failed(String)
}

enum KeychainError: LocalizedError, Equatable {
    /// The user denied or cancelled the access prompt, or the Keychain is
    /// locked and cannot ask.
    case accessDenied(OSStatus)
    /// A read that was not allowed to ask would have had to: macOS wants the
    /// user to allow access first (after a rebuild, say).
    case needsUser
    /// The item exists but its data is not UTF-8 text.
    case undecodable
    case status(OSStatus)

    init(status: OSStatus) {
        switch status {
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            self = .accessDenied(status)
        default:
            self = .status(status)
        }
    }

    var errorDescription: String? {
        switch self {
        case .accessDenied:
            return "Keychain access was denied."
        case .needsUser:
            return "macOS needs your permission to read the saved password."
        case .undecodable:
            return "The saved Keychain item could not be read as text."
        case .status(let status):
            let detail = SecCopyErrorMessageString(status, nil) as String?
            return "Keychain operation failed with status \(status)\(detail.map { " (\($0))" } ?? "")."
        }
    }
}

/// The credential store AppModel uses: the Keychain in the app, a fake in
/// tests (which must never touch the user's real Keychain).
protocol CredentialStore: Sendable {
    func password(for account: String) -> Result<String?, KeychainError>
    /// The same read, without the access prompt when `allowingUI` is false.
    /// Every store says how it keeps that promise: there is deliberately no
    /// default, so no store can fall back to the plain read (which may
    /// prompt) by accident.
    func password(for account: String, allowingUI: Bool) -> Result<String?, KeychainError>
    func save(_ password: String, for account: String) throws
    func delete(account: String) throws
    func exists(account: String) -> Bool
    /// Whether the password could be read with nobody there (no prompt).
    func silentRead(for account: String) -> KeychainSilentRead
}

extension CredentialStore {
    func silentRead(for account: String) -> KeychainSilentRead {
        switch password(for: account, allowingUI: false) {
        case .success(.some):
            return .readable
        case .success(nil):
            return .notFound
        case .failure(.needsUser), .failure(.accessDenied):
            return .needsUser
        case .failure(let error):
            return .failed(error.localizedDescription)
        }
    }
}

struct KeychainCredentialStore: CredentialStore {
    func password(for account: String) -> Result<String?, KeychainError> {
        KeychainPasswordStore.load(account: account)
    }

    func password(for account: String, allowingUI: Bool) -> Result<String?, KeychainError> {
        KeychainPasswordStore.load(account: account, allowingUI: allowingUI)
    }

    func save(_ password: String, for account: String) throws {
        try KeychainPasswordStore.save(password, account: account)
    }

    func delete(account: String) throws {
        try KeychainPasswordStore.delete(account: account)
    }

    func exists(account: String) -> Bool {
        KeychainPasswordStore.exists(account: account)
    }

    func silentRead(for account: String) -> KeychainSilentRead {
        KeychainPasswordStore.probe(account: account)
    }
}
