import Foundation
import Observation

/// Drives the per-host plugin manager: what is installed, what can be browsed,
/// and the install/uninstall operations on both.
@MainActor
@Observable
final class HerdrPluginManagerModel {

    enum ListState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    enum CatalogueState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    let connection: HostConnection
    private let catalogue: any PluginCatalogueFetching

    private(set) var installed: [InstalledPlugin] = []
    private(set) var setupStatus: [String: [PluginSetupActionStatus]] = [:]
    private(set) var setupCheckError: String?
    private var setupGeneration: UInt64 = 0
    private(set) var listState: ListState = .idle
    private(set) var isCheckingUpdates = false
    private(set) var pluginUpdates: [String: PluginUpdateStatus] = [:]
    private(set) var updateCheckError: String?
    /// Herdr's newest release for this host, once asked. The outer nil means not
    /// asked yet; the inner one that the question had no usable answer.
    private var herdrLatestVersion: String??

    private(set) var results: [CataloguePlugin] = []
    private(set) var catalogueState: CatalogueState = .idle

    /// A long operation the user should be watching rather than guessing at.
    ///
    /// Plugin work can take minutes -- a source build, a toolchain download --
    /// and a row-sized spinner does not carry that. This drives a modal instead,
    /// so it is obvious something is happening, what it is, and that it is
    /// expected to take a while.
    struct Operation: Equatable {
        let title: String
        var step: String
        /// Set when the wait is legitimately long, so a slow step does not read
        /// as a hang.
        var isSlow: Bool = false
    }

    private(set) var operation: Operation?

    /// The plugin id currently being installed or removed, so only its own row
    /// shows a spinner rather than the whole list going inert.
    /// nil until a probe answers (or when it failed); the sheet hides the row.
    private(set) var updateStatus: HerdrUpdateStatus?

    /// The plugins of a repository that turned out to hold more than one, by the
    /// repository's `owner/repo`. Each is a source `install(source:ref:)` takes.
    private(set) var pluginChoices: [String: [String]] = [:]

    /// Plugins found to draw pictures in the terminal, which the app does not
    /// install: by the `owner/repo` of their row and by their source, with the
    /// reason shown to the user.
    private(set) var pictureBlocked: [String: String] = [:]

    private(set) var busyIdentifier: String?
    private(set) var errorMessage: String?
    private(set) var noticeMessage: String?
    /// Set when an install failed only because the host lacks a build
    /// toolchain, so the UI can offer to fix it rather than leaving the user to
    /// go and do it by hand on a machine the app already has a shell on.
    private(set) var missingToolchain: (tool: BuildToolchainInstaller.Tool, source: String, ref: String?)?
    /// Populated only when the automatic install has actually failed, so the
    /// manual steps appear as a fallback rather than as noise beside a button
    /// that usually works.
    private(set) var manualSteps: [String] = []
    /// The host's platform, learned during a toolchain install.
    private(set) var hostPlatform: BuildToolchainInstaller.Platform = .unknown
    private(set) var hostHasBrew = false

    init(connection: HostConnection, catalogue: any PluginCatalogueFetching = GitHubPluginCatalogue()) {
        self.connection = connection
        self.catalogue = catalogue
    }

    var isBusy: Bool { busyIdentifier != nil }
    var installedActionsBlocked: Bool { isBusy || isCheckingUpdates }

    /// Nil until both Herdr's status and its release list have been asked for, so
    /// the row never claims "up to date" or "could not check" before it knows.
    var herdrOffer: HerdrUpdateOffer? {
        guard let status = updateStatus, let latest = herdrLatestVersion else { return nil }
        return HerdrUpdateOffer(status: status, latestVersion: latest)
    }

    /// True once the check has found this exact installed revision to be the
    /// newest upstream. False while unchecked, failed, or when an update exists.
    func isUpToDate(_ plugin: InstalledPlugin) -> Bool {
        guard let status = pluginUpdates[plugin.pluginID], status.error == nil,
              let installed = status.installedCommit?.lowercased(), installed == status.availableCommit?.lowercased(),
              installed == plugin.resolvedCommit?.lowercased() else { return false }
        return true
    }

    func availableUpdate(for plugin: InstalledPlugin) -> PluginUpdateStatus? {
        guard let status = pluginUpdates[plugin.pluginID], status.isAvailable,
              status.installedCommit?.lowercased() == plugin.resolvedCommit?.lowercased(),
              status.source.split(separator: "/").prefix(2).joined(separator: "/").lowercased()
                == plugin.originRepository?.lowercased() else { return nil }
        return status
    }

    func isInstalled(_ fullName: String) -> Bool {
        installed.contains { $0.originRepository?.lowercased() == fullName.lowercased() }
    }

    /// Whether the plugin from exactly this source is installed: one folder of a
    /// repository that holds several plugins, not just any of them.
    func isInstalled(source: String) -> Bool {
        installed.contains { $0.originSource?.lowercased() == source.lowercased() }
    }

    // MARK: - Installed list

    func refresh() async {
        guard !installedActionsBlocked else { return }
        guard let service = connection.provisioningCommandRunner else {
            listState = .failed("Not connected to this host.")
            return
        }
        isCheckingUpdates = true
        pluginUpdates = [:]
        updateCheckError = nil
        herdrLatestVersion = nil
        defer { isCheckingUpdates = false }
        listState = .loading
        do {
            installed = try await HerdrPluginManagement.list(using: service)
            try Task.checkCancellation()
            listState = .loaded
        } catch {
            guard !Task.isCancelled else { return }
            listState = .failed(Self.message(for: error))
            return
        }
        await refreshSetup(using: service)
        // Best-effort: the sheet still works with no update row, so a failed
        // probe stays silent rather than burying the plugin list in an error.
        updateStatus = try? await HerdrUpdate.probe(using: service)
        if updateStatus != nil {
            // `herdr status` knows what is installed, not whether a newer release
            // exists. Best-effort like the probe: no answer leaves the update possible.
            let release = try? await HostSoftwareProvisioning.herdrRelease(using: service)
            guard !Task.isCancelled else { return }
            herdrLatestVersion = .some(release?.latestVersion)
        }
        guard !Task.isCancelled, !installed.isEmpty else { return }
        do {
            let statuses = try await HostSoftwareProvisioning.pluginUpdates(using: service)
            try Task.checkCancellation()
            for status in statuses { pluginUpdates[status.pluginID] = status }
        } catch {
            guard !Task.isCancelled else { return }
            updateCheckError = "Could not check for plugin updates: \(Self.message(for: error))"
        }
    }

    func actionStatus(_ actionID: String, pluginID: String) -> PluginSetupActionStatus? {
        setupStatus[pluginID]?.first { $0.id == actionID }
    }

    func setupActions(for plugin: InstalledPlugin) -> [PluginAction] {
        plugin.actions.filter { action in
            action.contexts.isEmpty && (plugin.keybindingInstallers.contains(action)
                || actionStatus(action.id, pluginID: plugin.pluginID) != nil)
        }
    }

    private func refreshSetup(using service: SSHService) async {
        setupGeneration &+= 1
        let generation = setupGeneration
        setupStatus = [:]
        setupCheckError = nil
        do {
            let statuses = try await HostSoftwareProvisioning.pluginStatus(using: service)
            guard generation == setupGeneration else { return }
            for status in statuses {
                setupStatus[status.pluginID] = status.actions
            }
        } catch {
            guard generation == setupGeneration else { return }
            setupCheckError = "Setup checks failed: \(error.localizedDescription)"
        }
    }

    func refreshSetupIfIdle() async {
        guard !installedActionsBlocked, listState == .loaded, let service = connection.provisioningCommandRunner else { return }
        await refreshSetup(using: service)
    }

    // MARK: - Catalogue

    func search(_ query: String) async {
        catalogueState = .loading
        errorMessage = nil
        pluginChoices = [:]
        do {
            results = try await catalogue.search(query)
            catalogueState = .loaded
        } catch {
            results = []
            catalogueState = .failed(Self.message(for: error))
        }
    }

    /// Finds the plugin in a repository, then installs it.
    ///
    /// Done per row on demand, never for a whole page: the topic alone does not
    /// make a repository a plugin (plenty of unrelated projects wear the tag),
    /// and unauthenticated GitHub allows only a handful of requests a minute.
    ///
    /// The plugin is installed from where its manifest is, which is often a
    /// folder of the repository and not its top. A repository with several
    /// plugins is not guessed at: they are offered under its row instead.
    func verifyThenInstall(_ plugin: CataloguePlugin) async {
        guard !installedActionsBlocked else { return }
        busyIdentifier = plugin.fullName
        operation = Operation(title: plugin.repositoryName, step: "Checking the repository…")
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil

        var sources = [plugin.fullName]
        do {
            sources = try await catalogue.pluginSources(in: plugin.fullName)
        } catch {
            // A rate limit must not block the install: verification is a
            // courtesy, and `herdr plugin install` fails safely by itself.
            noticeMessage = "Could not pre-check \(plugin.fullName): \(Self.message(for: error))"
        }
        switch sources.count {
        case 0:
            errorMessage = """
                \(plugin.fullName) carries the herdr-plugin topic but has no \
                herdr-plugin.toml in any of its folders, so Herdr cannot install it.
                """
        case 1:
            guard await !refusesForPictures(sources[0], listedAs: plugin.fullName) else { return }
            await performInstall(source: sources[0], ref: nil, identifier: plugin.fullName)
        default:
            pluginChoices[plugin.fullName] = sources
            noticeMessage = "\(plugin.fullName) holds \(sources.count) plugins. Choose which to install under its name."
        }
    }

    // MARK: - Operations

    func install(source: String, ref: String?) async {
        guard !installedActionsBlocked else { return }
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HerdrPluginManagement.isValidSource(trimmed) else {
            errorMessage = "\"\(trimmed)\" is not an owner/repo path."
            return
        }
        busyIdentifier = trimmed
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil
        operation = Operation(title: trimmed, step: "Checking the repository…")
        guard await !refusesForPictures(trimmed, listedAs: trimmed) else { return }
        await performInstall(source: trimmed, ref: ref, identifier: trimmed)
    }

    /// True when the plugin draws pictures in the terminal. It is then not
    /// installed, its row says so from now on, and the user is told why.
    private func refusesForPictures(_ source: String, listedAs name: String) async -> Bool {
        if pictureBlocked[name] == nil {
            guard let need = await catalogue.pictureNeed(of: source) else { return false }
            let reason = """
                \(source) draws pictures in the terminal: its \(need.file) mentions "\(need.phrase)". \
                AI Manager does not support pictures, and a program that draws them can freeze \
                the session, so it is not installed from here.
                """
            pictureBlocked[name] = reason
            pictureBlocked[source] = reason
        }
        errorMessage = pictureBlocked[name]
        return true
    }

    private func performInstall(source: String, ref: String?, identifier: String) async {
        guard let service = connection.provisioningCommandRunner else {
            errorMessage = "Not connected to this host."
            return
        }
        // A plugin with no prebuilt binary is compiled on the host, so this step
        // is minutes rather than seconds and has to say so.
        operation = Operation(title: source, step: "Checking and installing required dependencies…", isSlow: true)
        missingToolchain = nil
        manualSteps = []
        do {
            if let ref, !ref.isEmpty, !HerdrPluginManagement.isValidRef(ref) {
                throw HerdrPluginManagement.Failure.invalidSource(ref)
            }
            let plan = try await HostSoftwareProvisioning.preparePlugin(source: source, ref: ref, using: service)
            operation?.step = "Dependencies verified. Installing and activating the plugin…"
            installed = try await install(plan, source: source, ref: ref, trackingRef: nil,
                                          desiredEnabled: true, using: service)
            pluginUpdates.removeValue(forKey: plan.pluginID)
            listState = .loaded
            operation?.step = "Verifying setup actions on this host…"
            await refreshSetup(using: service)
            noticeMessage = "Installed and activated \(source). Dependencies verified."
            missingToolchain = nil
        } catch let failure as HerdrPluginManagement.Failure {
            errorMessage = Self.message(for: failure)
            if case .buildToolchainMissing(let tool, _) = failure,
               let known = BuildToolchainInstaller.Tool(rawValue: tool) {
                missingToolchain = (known, source, ref)
            }
            if let current = try? await HerdrPluginManagement.list(using: service) {
                installed = current
                listState = .loaded
                await refreshSetup(using: service)
            }
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    /// Lets Herdr install the prepared plugin, and installs build tools only when
    /// that has failed.
    ///
    /// A plugin that builds with a script of its own usually downloads a
    /// ready-made program, so the compiler and toolchain its source would need
    /// are not asked of the host beforehand: on a Windows host that would be
    /// Visual Studio's build tools, for a plugin that never compiles anything.
    /// When the install fails and such tools are missing, they are installed
    /// and the install is tried once more.
    ///
    /// - Parameters:
    ///   - ref: what the plan was prepared with, so that preparing again records
    ///     the same branch or tag for later update checks.
    ///   - trackingRef: likewise.
    private func install(_ plan: PluginDependencyPlan, source: String, ref: String?, trackingRef: String?,
                         desiredEnabled: Bool, using service: SSHService) async throws -> [InstalledPlugin] {
        let first: HerdrPluginManagement.Failure
        do {
            return try await HerdrPluginManagement.install(
                source: source, ref: plan.ref, expectedPluginID: plan.pluginID,
                desiredEnabled: desiredEnabled, using: service
            )
        } catch let failure as HerdrPluginManagement.Failure {
            first = failure
        }
        // Only an install that ran and failed is worth build tools.
        switch first {
        case .installFailed, .buildToolchainMissing: break
        default: throw first
        }
        let tools = plan.deferred ?? []
        guard !tools.isEmpty else { throw first }

        let named = tools.joined(separator: ", ")
        operation?.step = "The plugin needs building on this host. Installing build tools (\(named))…"
        let again: PluginDependencyPlan
        do {
            again = try await HostSoftwareProvisioning.preparePlugin(
                source: source, ref: ref, trackingRef: trackingRef, toolchain: true, using: service
            )
        } catch {
            // The older, narrower installer stays on offer for the one tool it knows.
            if case .buildToolchainMissing(let tool, _) = first,
               let known = BuildToolchainInstaller.Tool(rawValue: tool) {
                missingToolchain = (known, source, ref)
            }
            throw HerdrPluginManagement.Failure.installFailed(
                Self.reason(of: first)
                    + "\nThe build tools it may need (\(named)) could not be installed either: "
                    + error.localizedDescription
            )
        }
        guard again.pluginID == plan.pluginID, again.ref == plan.ref else {
            throw HerdrPluginManagement.Failure.installFailed(
                "The plugin changed upstream while its build tools were being installed. Try again.")
        }
        operation?.step = "Build tools installed. Installing the plugin again…"
        return try await HerdrPluginManagement.install(
            source: source, ref: plan.ref, expectedPluginID: plan.pluginID,
            desiredEnabled: desiredEnabled, using: service
        )
    }

    /// Why an install failed, without the "Install failed:" its message starts with.
    private static func reason(of failure: HerdrPluginManagement.Failure) -> String {
        if case .installFailed(let reason) = failure { return reason }
        return message(for: failure)
    }

    func update(_ plugin: InstalledPlugin) async {
        guard !installedActionsBlocked,
              installed.contains(plugin), let update = availableUpdate(for: plugin),
              let commit = update.availableCommit else { return }
        guard let service = connection.provisioningCommandRunner else {
            errorMessage = "Not connected to this host."
            return
        }
        busyIdentifier = plugin.pluginID
        operation = Operation(title: plugin.name, step: "Checking update dependencies…", isSlow: true)
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil
        missingToolchain = nil
        manualSteps = []
        do {
            let plan = try await HostSoftwareProvisioning.preparePlugin(
                source: update.source, ref: commit, trackingRef: update.trackingRef, using: service
            )
            guard plan.pluginID == plugin.pluginID, plan.source == update.source, plan.ref == commit else {
                throw HerdrPluginManagement.Failure.installFailed("The update's plugin identity or revision changed. Refresh and try again.")
            }
            operation?.step = "Dependencies verified. Updating the plugin…"
            installed = try await install(plan, source: update.source, ref: commit, trackingRef: update.trackingRef,
                                          desiredEnabled: plugin.enabled, using: service)
            pluginUpdates.removeValue(forKey: plugin.pluginID)
            listState = .loaded
            operation?.step = "Verifying setup actions on this host…"
            await refreshSetup(using: service)
            noticeMessage = "Updated \(plugin.name). Reopen any running plugin views to use the update."
        } catch {
            errorMessage = "Could not update \(plugin.name): \(Self.message(for: error))"
            if let current = try? await HerdrPluginManagement.list(using: service) { installed = current }
        }
    }

    func uninstall(_ plugin: InstalledPlugin) async {
        guard !installedActionsBlocked else { return }
        guard let service = connection.provisioningCommandRunner else {
            errorMessage = "Not connected to this host."
            return
        }
        busyIdentifier = plugin.pluginID
        operation = Operation(title: plugin.name, step: "Removing from the host…")
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil
        do {
            installed = try await HerdrPluginManagement.uninstall(
                pluginID: plugin.pluginID, using: service
            )
            noticeMessage = "Removed \(plugin.name)."
            setupStatus.removeValue(forKey: plugin.pluginID)
            pluginUpdates.removeValue(forKey: plugin.pluginID)
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    /// Install the toolchain the last failed install needed, then retry it.
    ///
    /// Retrying automatically is the point: installing `cargo` is not the thing
    /// the user asked for, it is a prerequisite, so leaving them to press
    /// Install again would be busywork.
    func installMissingToolchainAndRetry() async {
        guard !installedActionsBlocked else { return }
        guard let pending = missingToolchain else { return }
        guard let service = connection.provisioningCommandRunner else {
            errorMessage = "Not connected to this host."
            return
        }
        busyIdentifier = pending.source
        operation = Operation(
            title: pending.source,
            step: "Installing \(pending.tool.rawValue) on the host…",
            isSlow: true
        )
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil

        do {
            let context = try await BuildToolchainInstaller.install(pending.tool, using: service)
            hostPlatform = context.platform
            hostHasBrew = context.hasBrew
        } catch let failure as BuildToolchainInstaller.Failure {
            noticeMessage = nil
            errorMessage = Self.message(for: failure)
            if case .detected(let platform, let brew) = failure.context {
                hostPlatform = platform
                hostHasBrew = brew
            }
            manualSteps = BuildToolchainInstaller.manualSteps(
                for: pending.tool, platform: hostPlatform, hasBrew: hostHasBrew
            )
            return
        } catch {
            noticeMessage = nil
            errorMessage = Self.message(for: error)
            manualSteps = BuildToolchainInstaller.manualSteps(
                for: pending.tool, platform: hostPlatform, hasBrew: hostHasBrew
            )
            return
        }
        manualSteps = []
        missingToolchain = nil
        operation?.step = "Installed \(pending.tool.rawValue). Retrying the plugin…"
        await performInstall(source: pending.source, ref: pending.ref, identifier: pending.source)
    }

    // MARK: - File transfer wiring

    /// The plugin this app can additionally wire up for host -> iPad transfer.
    static let fileViewerRepository = HerdrPluginInstaller.pluginSource

    func isFileViewer(_ plugin: InstalledPlugin) -> Bool {
        plugin.originRepository?.lowercased() == Self.fileViewerRepository.lowercased()
            || plugin.pluginID == HerdrPluginInstaller.pluginID
    }

    /// Bind the viewer's keys and point its `open` command at `msam-send`.
    ///
    /// Lives on the installed plugin's own row rather than in a separate setup
    /// card: installing plugins belongs to one place, and this is the step that
    /// only makes sense once THIS plugin is present.
    func updateHerdr() async {
        guard !installedActionsBlocked, herdrOffer?.canUpdate ?? true else { return }
        guard let service = connection.provisioningCommandRunner else {
            errorMessage = "Not connected to this host."
            return
        }
        busyIdentifier = "herdr.update"
        operation = Operation(title: "Herdr", step: "Downloading and installing…")
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil

        do {
            let result = try await HerdrUpdate.update(using: service)
            var parts = [result.output]
            if let version = result.refreshed?.serverVersion {
                parts.append("The server is now running \(version).")
            } else {
                parts.append("The session may blip while the server hands off; it reattaches on its own.")
            }
            noticeMessage = parts.joined(separator: " ")
            updateStatus = result.refreshed ?? updateStatus
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    func installKeybinding(_ action: PluginAction, for plugin: InstalledPlugin) async {
        guard !installedActionsBlocked else { return }
        guard let service = connection.provisioningCommandRunner else {
            errorMessage = "Not connected to this host."
            return
        }
        busyIdentifier = plugin.pluginID
        operation = Operation(title: plugin.name, step: "Running \(action.title)…")
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil

        do {
            await refreshSetup(using: service)
            guard actionStatus(action.id, pluginID: plugin.pluginID)?.canInstall == true else {
                errorMessage = actionStatus(action.id, pluginID: plugin.pluginID)?.detail
                    ?? setupCheckError ?? "This action's setup state could not be verified."
                return
            }
            // The action's own output is the report: each plugin binds
            // different keys, so only it can say what it did.
            noticeMessage = try await HerdrPluginManagement.invokeAction(
                pluginID: plugin.pluginID, actionID: action.id, using: service
            )
            await refreshSetup(using: service)
            guard actionStatus(action.id, pluginID: plugin.pluginID)?.isReady == true else {
                noticeMessage = nil
                errorMessage = "The action completed, but its setup did not verify. "
                    + (actionStatus(action.id, pluginID: plugin.pluginID)?.detail ?? setupCheckError ?? "Refresh and check the host configuration.")
                return
            }
            noticeMessage = "\(action.title): verified on this host."
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    func configureFileTransfer(for plugin: InstalledPlugin) async {
        guard !installedActionsBlocked else { return }
        guard let service = connection.provisioningCommandRunner else {
            errorMessage = "Not connected to this host."
            return
        }
        busyIdentifier = plugin.pluginID
        operation = Operation(title: plugin.name, step: "Wiring up file transfer…")
        defer { busyIdentifier = nil; operation = nil }
        errorMessage = nil
        noticeMessage = nil

        var notes: [String] = []
        do {
            await refreshSetup(using: service)
            guard actionStatus("msam-file-transfer", pluginID: plugin.pluginID)?.canInstall == true else {
                errorMessage = actionStatus("msam-file-transfer", pluginID: plugin.pluginID)?.detail ?? setupCheckError
                return
            }
            if service.isWindows {
                // Nothing of the Unix setup below runs there: it is shell script
                // throughout. The host helper does the same three things itself.
                let setup = try await HostSoftwareProvisioning.setUpFileTransfer(using: service)
                if !setup.isReady { notes.append(setup.detail) }
            } else {
                let keys = try await HerdrPluginInstaller.bindKeys(using: service)
                if keys.keybind == .conflict {
                    notes.append("`prefix+f` was already bound, so it was left alone.")
                }
                let send = try await MSAMSendInstaller.install(using: service)
                if send.configOutcome == .conflict {
                    notes.append("The viewer's `open` command was already set, so it was left alone: "
                                 + send.configPath)
                }
            }
        } catch {
            errorMessage = Self.message(for: error)
            return
        }
        await refreshSetup(using: service)
        guard actionStatus("msam-file-transfer", pluginID: plugin.pluginID)?.isReady == true else {
            errorMessage = "File transfer setup did not verify. " + notes.joined(separator: " ")
            return
        }
        noticeMessage = ([
            "Ready — press ctrl+b then f, then O on a file. Reopen the viewer if it is already open."
        ] + notes).joined(separator: " ")
    }

    // MARK: - Wording

    static func message(for error: Error) -> String {
        if let failure = error as? HerdrPluginManagement.Failure {
            switch failure {
            case .buildToolchainMissing(let tool, let plugin):
                return "\(plugin) has no prebuilt binary for this host and must be built from "
                    + "source, but `\(tool)` is not installed there. Install \(tool) on the host, "
                    + "then try again."
            case .invalidSource(let value):
                return "\"\(value)\" is not a valid owner/repo path."
            case .listFailed(let reason):
                return "Could not list plugins: \(reason)"
            case .installFailed(let reason):
                return "Install failed: \(reason)"
            case .uninstallFailed(let reason):
                return "Uninstall failed: \(reason)"
            case .actionFailed(let reason):
                return "The action failed: \(reason)"
            }
        }
        if let failure = error as? HerdrUpdate.Failure {
            switch failure {
            case .statusFailed(let reason):
                return "Could not read Herdr's status: \(reason)"
            case .updateFailed(let reason):
                return "The update failed: \(reason)"
            }
        }
        if let failure = error as? BuildToolchainInstaller.Failure {
            switch failure {
            case .unsupportedTool(let tool):
                return "This app cannot install \(tool) for you. Install it on the host, then retry."
            case .unsupportedPlatform(let platform):
                return "Could not tell what kind of host this is (\(platform.rawValue)), so the "
                    + "toolchain cannot be installed automatically."
            case .installFailed(let reason):
                return "Could not install the toolchain: \(reason)"
            case .stillMissing(let tool):
                return "\(tool) still is not on the host's PATH after installing. Herdr runs plugin "
                    + "builds in its own login shell, so it may need restarting to pick it up."
            }
        }
        if let failure = error as? MSAMSendInstaller.Failure {
            switch failure {
            case .notConnected: return "Connect to this host first."
            case .uploadFailed(let reason): return "Could not install msam-send: \(reason)"
            case .verificationFailed(let reason): return "msam-send did not verify: \(reason)"
            }
        }
        if let failure = error as? HerdrPluginInstaller.Failure {
            switch failure {
            case .noToolchain: return "The host has no Rust toolchain to build with."
            case .installFailed(let reason): return "Could not configure the viewer: \(reason)"
            }
        }
        if let failure = error as? PluginCatalogueError {
            switch failure {
            case .rateLimited:
                return "GitHub is rate-limiting the catalogue. Wait a minute and try again."
            case .unavailable(let reason):
                return "The plugin catalogue is unavailable: \(reason)"
            }
        }
        return error.localizedDescription
    }
}
