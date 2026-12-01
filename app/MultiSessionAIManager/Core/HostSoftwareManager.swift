import Foundation
import Observation

struct HostAgentInstallation: Decodable, Identifiable, Equatable, Sendable {
    let id: AgentToolID
    let installed: Bool
    let version: String?
    let path: String?
    let error: String?
}

struct PluginSetupActionStatus: Decodable, Equatable, Sendable {
    let id: String
    let state: String
    let detail: String
    var canInstall: Bool { state == "missing" }
    var isReady: Bool { state == "ready" }
}

struct PluginSetupStatus: Decodable, Sendable {
    let pluginID: String
    let actions: [PluginSetupActionStatus]
}

struct PluginUpdateStatus: Decodable, Equatable, Sendable {
    let pluginID: String
    let source: String
    let installedCommit: String?
    let availableCommit: String?
    let trackingRef: String?
    let error: String?
    /// The version each manifest declares. Nil from a host helper that predates
    /// them, and `availableVersion` also when the upstream manifest could not be read.
    var installedVersion: String? = nil
    var availableVersion: String? = nil

    /// What the update changes, for the plugin's row: "1.17.0 → 1.18.0".
    ///
    /// Authors often change a plugin without touching its version number, and then
    /// "1.18.0 → 1.18.0" would say nothing, so the commits stand in:
    /// "1.18.0 · 11de5a1 → d17a068". Nil when there is no update.
    /// - Parameter installedVersion: the version Herdr lists for the plugin, used
    ///   when the helper reported none.
    func change(installedVersion listed: String) -> String? {
        guard isAvailable, let installedCommit, let availableCommit else { return nil }
        let from = [installedVersion, listed].compactMap { $0 }.first { !$0.isEmpty }
        if let from, let to = availableVersion, !to.isEmpty, to != from {
            return "\(from) → \(to)"
        }
        let commits = "\(installedCommit.prefix(7).lowercased()) → \(availableCommit.prefix(7).lowercased())"
        return from.map { "\($0) · \(commits)" } ?? commits
    }

    var isAvailable: Bool {
        guard error == nil, let installedCommit, let availableCommit,
              Self.isCommit(installedCommit), Self.isCommit(availableCommit),
              HerdrPluginManagement.isValidSource(source),
              trackingRef.map(HerdrPluginManagement.isValidRef) ?? true else { return false }
        return installedCommit.lowercased() != availableCommit.lowercased()
    }

    private static func isCommit(_ value: String) -> Bool {
        value.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }
}

/// The newest Herdr release for a host's update channel, as `herdr update` would see it.
struct HerdrRelease: Decodable, Equatable, Sendable {
    let channel: String?
    /// Nil on the preview channel, whose builds have no version to compare.
    let latestVersion: String?
}

struct PluginDependencyPlan: Decodable, Sendable {
    struct Dependency: Decodable, Sendable {
        let tool: String
        let status: String
    }
    let source: String
    let ref: String
    let pluginID: String
    let dependencies: [Dependency]
    /// Build tools the plugin's source would need and the host lacks. They were
    /// not installed: the plugin builds with a script of its own, which commonly
    /// downloads a ready-made program, so Herdr's install is tried without them
    /// first. Nil from a host helper that predates this.
    var deferred: [String]? = nil
}

/// What setting up file transfer on a Windows host ended with.
struct FileTransferSetup: Decodable, Equatable, Sendable {
    let state: String
    let detail: String
    /// The file viewer's own config file on the host.
    let configPath: String
    var isReady: Bool { state == "ready" }
}

/// Whether a host's CPU power can be read, and what would allow it.
///
/// A Mac gives that figure only to root. An administrator can allow the one
/// command that reads it; nothing can do so without their password.
struct PowerAccess: Decodable, Equatable, Sendable {
    /// `ready`, `missing`, or `unsupported` where there is nothing to allow.
    let state: String
    /// For `missing`: a command for a terminal on the host. It asks for an
    /// administrator's password at sudo's own prompt, then adds the rule.
    let command: String?

    var approvalCommand: String? {
        guard state == "missing", let command, !command.isEmpty else { return nil }
        return command
    }
}

enum HostSoftwareProvisioning {
    typealias Failure = HostHelperScript.Failure

    /// Content-addressed helper: updates take effect on the next operation,
    /// without replacing or restarting the metrics/agent daemon.
    static let helper = HostHelperScript(resource: "msam-host-software.py", folder: "msam-host-software",
                                         filename: "software.py", prefix: "MSAM_SOFTWARE=")

    private struct Response: Decodable {
        var agents: [HostAgentInstallation]?
        var plugins: [PluginSetupStatus]?
    }

    static func decode<T: Decodable>(_ type: T.Type, from output: String) throws -> T {
        try helper.decode(type, from: output, missing: "The host did not return a software check.")
    }

    private static func execute<T: Decodable>(_ type: T.Type, _ args: [String], using service: SSHService,
                                             timeout: Duration = .seconds(120)) async throws -> T {
        try await helper.execute(type, args, using: service, timeout: timeout,
                                 missing: "The host did not return a software check.",
                                 failure: "The host software operation failed.")
    }

    static func agents(using service: SSHService) async throws -> [HostAgentInstallation] {
        try await execute(Response.self, ["agents"], using: service).agents ?? []
    }

    static func install(_ tool: AgentToolID, using service: SSHService) async throws -> HostAgentInstallation {
        let result = try await execute(Response.self, ["install-agent", tool.rawValue], using: service, timeout: .seconds(2400))
        guard let agent = result.agents?.first(where: { $0.id == tool }), agent.installed else {
            throw Failure.failed("The installed CLI did not pass its version check.")
        }
        return agent
    }

    /// - Parameter toolchain: also install what building the plugin's source takes.
    ///   Asked for only after an install without it has failed.
    static func preparePlugin(source: String, ref: String?, trackingRef: String? = nil, toolchain: Bool = false,
                              using service: SSHService) async throws -> PluginDependencyPlan {
        try await execute(PluginDependencyPlan.self, ["prepare-plugin", source]
                          + (ref.flatMap { $0.isEmpty ? nil : $0 }.map { ["--ref", $0] } ?? [])
                          + (trackingRef.map { ["--tracking-ref", $0] } ?? [])
                          + (toolchain ? ["--toolchain"] : []),
                          using: service, timeout: .seconds(3600))
    }

    /// Windows hosts: bind the file viewer's keys, install the send script and
    /// point the viewer's `open` command at it. Unix hosts are set up with
    /// shell commands (`HerdrPluginInstaller`, `MSAMSendInstaller`).
    static func setUpFileTransfer(using service: SSHService) async throws -> FileTransferSetup {
        struct Answer: Decodable { let transfer: FileTransferSetup }
        return try await execute(Answer.self, ["file-transfer"], using: service).transfer
    }

    static func powerAccess(using service: SSHService) async throws -> PowerAccess {
        struct Answer: Decodable { let power: PowerAccess }
        return try await execute(Answer.self, ["power-access"], using: service, timeout: .seconds(60)).power
    }

    static func pluginStatus(using service: SSHService) async throws -> [PluginSetupStatus] {
        try await execute(Response.self, ["plugin-status"], using: service).plugins ?? []
    }

    static func herdrRelease(using service: SSHService) async throws -> HerdrRelease {
        try await execute(HerdrRelease.self, ["herdr-release"], using: service, timeout: .seconds(90))
    }

    static func pluginUpdates(using service: SSHService) async throws -> [PluginUpdateStatus] {
        struct Updates: Decodable { let updates: [PluginUpdateStatus] }
        return try await execute(Updates.self, ["plugin-updates"], using: service, timeout: .seconds(180)).updates
    }
}

@MainActor @Observable
final class HostSoftwareManager {
    let connection: HostConnection
    private(set) var agents: [HostAgentInstallation] = []
    private(set) var busy = false
    private(set) var step: String?
    private(set) var error: String?
    private(set) var notice: String?

    init(connection: HostConnection) { self.connection = connection }

    func refresh() async {
        guard !busy, let service = connection.provisioningCommandRunner else { return }
        busy = true
        defer { busy = false }
        error = nil
        do { agents = try await HostSoftwareProvisioning.agents(using: service) }
        catch { self.error = error.localizedDescription }
    }

    func install(_ tool: AgentToolID) async {
        guard !busy, let service = connection.provisioningCommandRunner else { return }
        busy = true
        step = "Checking dependencies, installing and verifying \(AgentToolRegistry.definition(for: tool).displayName)…"
        defer { busy = false; step = nil }
        error = nil
        notice = nil
        do {
            let result = try await HostSoftwareProvisioning.install(tool, using: service)
            agents.removeAll { $0.id == tool }
            agents.append(result)
            notice = "\(AgentToolRegistry.definition(for: tool).displayName) \(result.version ?? "") verified. Open the CLI in a host terminal to sign in."
        } catch { self.error = error.localizedDescription }
    }
}
