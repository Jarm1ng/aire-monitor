import HPCCore
import SwiftUI

// MARK: - Sheet or direct

/// What Connect does: sign in at once, exactly the plain sign-in with an
/// empty password field (the saved password is sent), or open the sign-in
/// sheet first, because that sign-in could only end in "password
/// required". A pure function of the account settings, so every Connect
/// (session bar, cluster page, overview card, banner) decides the same way.
enum ConnectDecision: Equatable {
    case signIn
    case sheet(SignInSheetReason)

    static func decide(
        username: String,
        route: ConnectionRoute,
        jumpHostname: String,
        rememberPassword: Bool,
        hasSavedPassword: Bool,
        savedPasswordRejected: Bool
    ) -> ConnectDecision {
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .sheet(.noUsername)
        }
        if route == .rashJump, jumpHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .sheet(.noJumpHost)
        }
        // The same order as the sign-in's own "password required" message.
        if !rememberPassword {
            return .sheet(.rememberOff)
        }
        if savedPasswordRejected {
            return .sheet(.savedPasswordRejected)
        }
        if !hasSavedPassword {
            return .sheet(.noSavedPassword)
        }
        return .signIn
    }

    /// Whether the sheet's Connect can start a sign-in: the same checks
    /// the sign-in makes before it queues anything, so the button is never
    /// enabled only to end in "Username is required".
    static func sheetCanConnect(
        username: String,
        route: ConnectionRoute,
        jumpHostname: String,
        typedPassword: String,
        savedPasswordWillBeUsed: Bool
    ) -> Bool {
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        if route == .rashJump, jumpHostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return !typedPassword.isEmpty || savedPasswordWillBeUsed
    }
}

/// Why the sign-in sheet is open; its one line under the title.
enum SignInSheetReason: Equatable {
    /// "Sign in with another account or password…".
    case userAsked
    case noUsername
    case noJumpHost
    case rememberOff
    case noSavedPassword
    case savedPasswordRejected
    /// A sign-in the user started was refused for its password (rejected
    /// or expired): the cluster's own words.
    case refused(String)
    /// A setup problem on this Mac (the project root, a host): the problem
    /// in its own words, with the Advanced rows open.
    case setupProblem(String)

    var message: String {
        switch self {
        case .userAsked:
            return "One university account signs in to every cluster."
        case .noUsername:
            return "Type your university username and password."
        case .noJumpHost:
            return "The rash route needs a jump host: set it under Advanced."
        case .rememberOff:
            return "Remember in Keychain is off, so each sign-in needs the password."
        case .noSavedPassword:
            return "No password is saved yet. With Remember in Keychain on, Connect uses it from then on."
        case .savedPasswordRejected:
            return "The saved password was rejected. Type the current one."
        case .refused(let message), .setupProblem(let message):
            return message
        }
    }

    /// The Advanced rows hold the fix.
    var opensAdvanced: Bool {
        switch self {
        case .noJumpHost, .setupProblem:
            return true
        default:
            return false
        }
    }

    /// The line's colour: a refusal is what just went wrong.
    var tone: StatusTone? {
        switch self {
        case .refused, .setupProblem:
            return .critical
        case .savedPasswordRejected:
            return .warning
        default:
            return nil
        }
    }

    var symbol: String? {
        if case .setupProblem = self {
            return "wrench.and.screwdriver.fill"
        }
        switch tone {
        case .critical:
            return "xmark.octagon.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        default:
            return nil
        }
    }
}

extension AppModel {
    var connectDecision: ConnectDecision {
        ConnectDecision.decide(
            username: username,
            route: connectionRoute,
            jumpHostname: jumpHostname,
            rememberPassword: rememberPassword,
            hasSavedPassword: hasSavedPassword,
            savedPasswordRejected: savedPasswordRejected
        )
    }

    /// The clusters a Connect without a cluster (the session bar's, a
    /// refusal's sheet) signs in to: every enabled one that is not live,
    /// not signing in and not on its startup probe — a probe may be about
    /// to confirm a live master. With none, the live ones: signing in to
    /// those again can only mean replacing them, which asks first.
    var connectTargets: [ClusterID] {
        let notLive = sessionsNeedingSignIn.filter { $0.presentation.primaryAction == .connect }
        if !notLive.isEmpty {
            return notLive.map(\.id)
        }
        return enabledSessions.filter(\.isLoggedIn).map(\.id)
    }
}

// MARK: - The window's sign-in flow

/// What the sheet does when its Connect is pressed.
struct SignInSheetRequest: Identifiable {
    enum Action {
        /// A plain sign-in (`signInOrConfirm`) to these clusters; nil for
        /// `AppModel.connectTargets`, resolved when Connect is pressed.
        case signIn([ClusterID]?)
        /// A confirmed Reconnect or Renew that had no password to send.
        case confirmed(SessionActionConfirmation)
    }

    let id = UUID()
    let action: Action
    let reason: SignInSheetReason
}

/// The main window's Connect and its session-action dialog. Connect asks
/// `ConnectDecision`: a usable saved password signs in at once, anything
/// else opens the sign-in sheet. Reconnect and Renew keep their
/// confirmation; once confirmed, they too open the sheet when there is no
/// password to send. Each action still calls the same AppModel method
/// (`signInOrConfirm`, `perform`). UI state only: nothing here changes how
/// a sign-in runs.
@MainActor
final class SignInFlow: ObservableObject {
    @Published var sheet: SignInSheetRequest?
    @Published var confirmation: SessionActionConfirmation?
    /// A confirmation the sheet's Connect handed back: asked once the sheet
    /// has gone (`sheetDismissed()`), never over it.
    private(set) var confirmationAfterSheet: SessionActionConfirmation?

    private let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    /// Connect for `ids`, or for every cluster that needs a sign-in.
    func connect(_ ids: [ClusterID]? = nil) {
        switch model.connectDecision {
        case .signIn:
            confirm(model.signInOrConfirm(ids ?? model.connectTargets))
        case .sheet(let reason):
            sheet = SignInSheetRequest(action: .signIn(ids), reason: reason)
        }
    }

    /// "Sign in with another account or password…".
    func signInWithAnotherAccount(_ ids: [ClusterID]? = nil) {
        sheet = SignInSheetRequest(action: .signIn(ids), reason: .userAsked)
    }

    /// A setup problem's "Check Settings…": the sheet on its Advanced
    /// rows, where the project root and hosts are; its Connect retries.
    func checkSetup(_ ids: [ClusterID], problem: String) {
        sheet = SignInSheetRequest(action: .signIn(ids), reason: .setupProblem(problem))
    }

    /// Shows a confirmation the model handed back (nil: nothing to ask).
    func confirm(_ confirmation: SessionActionConfirmation?) {
        if let confirmation {
            self.confirmation = confirmation
        }
    }

    /// The dialog's confirm button.
    func perform(_ confirmation: SessionActionConfirmation) {
        switch confirmation.kind {
        case .reconnect, .renew:
            if model.password.isEmpty, case .sheet(let reason) = model.connectDecision {
                sheet = SignInSheetRequest(action: .confirmed(confirmation), reason: reason)
                return
            }
        case .disconnect, .changeRoute:
            break
        }
        model.perform(confirmation)
        clearTypedPassword()
    }

    func dialogCancelled() {
        clearTypedPassword()
    }

    /// The sheet's Connect.
    func submit(_ request: SignInSheetRequest) {
        sheet = nil
        model.dismissPasswordRefusal()
        switch request.action {
        case .signIn(let ids):
            if let confirmation = model.signInOrConfirm(ids ?? model.connectTargets) {
                // Every target is live: replacing them asks first, once the
                // sheet has closed, and the typed password waits in the
                // field for the answer.
                confirmationAfterSheet = confirmation
                return
            }
        case .confirmed(let confirmation):
            model.perform(confirmation)
        }
        clearTypedPassword()
    }

    func cancel() {
        sheet = nil
        confirmationAfterSheet = nil
        model.dismissPasswordRefusal()
        clearTypedPassword()
    }

    /// The sheet has closed (its `onDismiss`): the confirmation its Connect
    /// handed back, if any, is asked now.
    func sheetDismissed() {
        guard sheet == nil, let pending = confirmationAfterSheet else {
            return
        }
        confirmationAfterSheet = nil
        confirmation = pending
    }

    /// A sign-in the user started was refused for its password: the sheet
    /// (again), with the cluster's words and an empty password field.
    func present(_ refusal: AppModel.PasswordRefusal) {
        model.password = ""
        sheet = SignInSheetRequest(action: .signIn(nil), reason: .refused(refusal.message))
    }

    /// The sign-in read the typed password when it was queued; the field
    /// does not keep it once the sheet and its dialog are closed.
    private func clearTypedPassword() {
        if sheet == nil, confirmation == nil, confirmationAfterSheet == nil {
            model.password = ""
        }
    }
}

private struct SignInFlowKey: EnvironmentKey {
    static let defaultValue: SignInFlow? = nil
}

extension EnvironmentValues {
    /// The main window's `SignInFlow`; nil outside it (previews, tests),
    /// where Connect does nothing.
    var signInFlow: SignInFlow? {
        get { self[SignInFlowKey.self] }
        set { self[SignInFlowKey.self] = newValue }
    }
}

// MARK: - The sheet

/// The sign-in sheet: route, account, password, Keychain, Duo option and
/// the advanced rows, with Cancel and Connect. Every field binds to the
/// same AppModel property, with the same locks, as the sidebar's form did.
struct SignInSheet: View {
    @ObservedObject var model: AppModel
    let request: SignInSheetRequest
    let onCancel: () -> Void
    let onConnect: () -> Void

    @State private var showsAdvanced = false
    @State private var routeConfirmation: SessionActionConfirmation?
    @FocusState private var focus: Field?
    @Environment(\.colorScheme) private var colorScheme

    private enum Field {
        case username
        case password
    }

    static let width: CGFloat = 460

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, Spacing.pageMargin)
                .padding(.top, Spacing.pageMargin)

            Form {
                Section {
                    Picker("Route", selection: routeSelection) {
                        ForEach(ConnectionRoute.allCases) { route in
                            Text(route.title).tag(route)
                        }
                    }
                    // Locked while any sign-in runs, so a route flip can't
                    // repoint an in-flight ControlMaster.
                    .disabled(model.isAnyLoginActive)
                } footer: {
                    Text(model.connectionRoute.detail)
                        .font(AppFont.caption)
                        .foregroundStyle(AppColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Section {
                    TextField("Username", text: $model.username, prompt: Text("Required"))
                        .focused($focus, equals: .username)
                        .accessibilityLabel("University username")
                        // Queued sign-ins send the password resolved for
                        // this account; editing it mid-chain must not be
                        // possible.
                        .disabled(model.isAnyLoginActive)
                    SecureField("Password", text: $model.password, prompt: Text(passwordPrompt))
                        .focused($focus, equals: .password)
                    Toggle("Remember in Keychain", isOn: $model.rememberPassword)
                    if model.offerToForgetSavedPassword {
                        HStack(spacing: Spacing.item) {
                            Text("Also remove the saved password from the Keychain?")
                            Spacer(minLength: Spacing.item)
                            Button("Remove", role: .destructive) {
                                model.forgetSavedPassword()
                            }
                            Button("Keep") {
                                model.dismissForgetSavedPasswordOffer()
                            }
                        }
                    }
                    TextField("Duo option", text: $model.duoOption, prompt: Text("1"))
                        .accessibilityLabel("Duo option number")
                        .disabled(model.isAnyLoginActive)
                }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                        ForEach(model.sessions) { session in
                            ClusterAdvancedRow(session: session, isLocked: model.isAnyLoginActive)
                        }
                        TextField("Jump host", text: $model.jumpHostname, prompt: Text(HPCDefaults.jumpHostname))
                            .disabled(model.connectionRoute != .rashJump || model.isAnyLoginActive)
                        TextField("Project root", text: $model.projectRoot, prompt: Text("Path to this project"))
                            // Return applies at once; otherwise the model
                            // applies it after a pause in typing.
                            .onSubmit { model.commitProjectRoot(model.projectRoot) }
                            // Queued sign-ins run the scripts under this root.
                            .disabled(model.isAnyLoginActive)
                            .help("The checkout of this app (it holds the scripts). Press Return to apply.")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            HStack(spacing: Spacing.item) {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(connectTitle, action: onConnect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canConnect)
            }
            .padding(.horizontal, Spacing.pageMargin)
            .padding(.bottom, Spacing.pageMargin)
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .pageRoot()
        .onAppear {
            focus = model.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .username : .password
            showsAdvanced = request.reason.opensAdvanced
        }
        .sessionActionConfirmation($routeConfirmation, model: model)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.iconToLabel) {
            Text(title)
                .font(AppFont.sectionTitle)
            if let tone = request.reason.tone, let symbol = request.reason.symbol {
                Label {
                    Text(request.reason.message)
                        .foregroundStyle(tone.color.legibleText(in: colorScheme))
                } icon: {
                    Image(systemName: symbol)
                        .foregroundStyle(tone.color)
                }
                .font(AppFont.body)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(request.reason.message)
                    .font(AppFont.body)
                    .foregroundStyle(AppColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        switch request.action {
        case .confirmed(let confirmation):
            return confirmation.kind == .renew
                ? "Renew Every Session"
                : "Reconnect \(SessionActionConfirmation.join(confirmation.clusterNames))"
        case .signIn(let ids):
            let names = (ids ?? model.connectTargets).compactMap { model.session(for: $0)?.displayName }
            return names.isEmpty ? "Sign In" : "Sign In to \(SessionActionConfirmation.join(names))"
        }
    }

    private var connectTitle: String {
        switch request.action {
        case .confirmed(let confirmation):
            return confirmation.confirmTitle
        case .signIn:
            return "Connect"
        }
    }

    /// An empty field sends the saved password when there is a usable one.
    private var passwordPrompt: String {
        model.savedPasswordWillBeUsed ? "Saved in Keychain" : "Required"
    }

    private var canConnect: Bool {
        ConnectDecision.sheetCanConnect(
            username: model.username,
            route: model.connectionRoute,
            jumpHostname: model.jumpHostname,
            typedPassword: model.password,
            savedPasswordWillBeUsed: model.savedPasswordWillBeUsed
        )
    }

    /// The picker never writes the route straight to the model: switching
    /// closes every current master, so `changeRouteOrConfirm` either
    /// switches at once (nothing would end) or hands back the dialog.
    private var routeSelection: Binding<ConnectionRoute> {
        Binding(
            get: { model.connectionRoute },
            set: { route in
                routeConfirmation = model.changeRouteOrConfirm(to: route)
            }
        )
    }
}

/// One cluster in the sheet's Advanced rows: monitored or not, and its
/// login host.
struct ClusterAdvancedRow: View {
    @ObservedObject var session: ClusterSession
    let isLocked: Bool

    var body: some View {
        Toggle("Monitor \(session.displayName)", isOn: $session.isEnabled)
            .disabled(isLocked)
        TextField("\(session.displayName) host", text: $session.hostname, prompt: Text(session.profile.defaultHostname))
            .disabled(!session.isEnabled || isLocked)
    }
}
