import Foundation
import Testing
@testable import MultiSessionAIManager

/// A host added without Herdr: its tab is a login shell, and nothing on the
/// host is installed, started or written by connecting to it.
@Suite @MainActor struct TerminalOnlyHostTests {
    // MARK: - The saved host

    @Test func aHostSavedBeforeThereWasAChoiceIsAHerdrHost() throws {
        let legacy = """
        [{"id":"7F0D6C3A-6E5B-4E0A-9A53-0C1B2D3E4F50","name":"old","address":"192.0.2.7","port":22,
          "username":"alice","keyID":"k","defaultWorkdir":""}]
        """
        let hosts = try JSONDecoder().decode([Host].self, from: Data(legacy.utf8))
        #expect(hosts.first?.kind == .herdr)
        #expect(hosts.first?.usesHerdr == true)
    }

    @Test func aKindThisBuildDoesNotKnowDoesNotLoseTheHosts() throws {
        // A newer build may save a third kind. Failing to decode it would empty
        // the whole list, because the store reads all hosts as one value.
        let newer = """
        [{"id":"7F0D6C3A-6E5B-4E0A-9A53-0C1B2D3E4F51","name":"new","address":"192.0.2.8","port":22,
          "username":"alice","keyID":"k","defaultWorkdir":"","kind":"something-later"}]
        """
        let hosts = try JSONDecoder().decode([Host].self, from: Data(newer.utf8))
        #expect(hosts.count == 1)
        #expect(hosts.first?.kind == .herdr)
    }

    @Test func aTerminalOnlyHostSurvivesBeingSavedAndLoaded() throws {
        let defaults = try #require(UserDefaults(suiteName: "TerminalOnlyHostTests.\(UUID().uuidString)"))
        let store = HostStore(defaults: defaults)
        store.add(Host(name: "jump", address: "192.0.2.9", username: "alice", keyID: "k",
                       defaultWorkdir: "", kind: .terminal))

        let reloaded = HostStore(defaults: defaults)
        #expect(reloaded.hosts.map(\.kind) == [.terminal])
        #expect(reloaded.hosts.first?.usesHerdr == false)
    }

    // MARK: - The command in the tab

    @Test func theTabRunsTheLoginShellAndNothingElse() {
        #expect(ShellLaunchCommand.launch(workdir: "") == #"exec "${SHELL:-/bin/sh}" -l"#)
        #expect(ShellLaunchCommand.launch(workdir: "  ") == ShellLaunchCommand.loginShell)
        // Nothing is looked for, so nothing can be reported missing.
        #expect(!ShellLaunchCommand.launch(workdir: "/srv").contains("herdr"))
        #expect(!ShellLaunchCommand.launch(workdir: "/srv").contains("MSAM_"))
    }

    @Test func theWorkingDirectoryIsOneQuotedWord() {
        #expect(ShellLaunchCommand.launch(workdir: "/srv/my app")
            == #"cd '/srv/my app' 2>/dev/null; exec "${SHELL:-/bin/sh}" -l"#)
        // A folder name is data, never shell.
        #expect(ShellLaunchCommand.directoryArgument("/tmp/x'; rm -rf ~; '") == #"'/tmp/x'\''; rm -rf ~; '\'''"#)
        #expect(ShellLaunchCommand.directoryArgument("$(reboot)") == "'$(reboot)'")
    }

    @Test func aLeadingTildeStillMeansTheHomeFolder() {
        #expect(ShellLaunchCommand.directoryArgument("~") == nil)
        #expect(ShellLaunchCommand.directoryArgument("~/") == nil)
        #expect(ShellLaunchCommand.directoryArgument("~/work/app") == #""$HOME"/'work/app'"#)
        // Only a leading one: elsewhere it is part of a name.
        #expect(ShellLaunchCommand.directoryArgument("/srv/~backup") == "'/srv/~backup'")
    }

    @Test func aWindowsHostGetsPowerShellThatStaysOpen() throws {
        let command = ShellLaunchCommand.windowsLaunch(workdir: #"C:\Users\O'Brien\src"#)
        #expect(command.hasPrefix("powershell.exe -NoLogo -NoExit -EncodedCommand "))
        // It must stay a shell: the app's bounded commands forbid input and exit.
        #expect(!command.contains("-NonInteractive"))
        let encoded = try #require(command.split(separator: " ").last)
        let bytes = try #require(Data(base64Encoded: String(encoded)))
        let script = try #require(String(data: bytes, encoding: .utf16LittleEndian))
        #expect(script == ShellLaunchCommand.windowsScript(workdir: #"C:\Users\O'Brien\src"#))
        #expect(script.contains(#"Set-Location -LiteralPath 'C:\Users\O''Brien\src'"#))
        #expect(!ShellLaunchCommand.windowsScript(workdir: "").contains("Set-Location"))
    }

    // MARK: - The session

    @Test func aTerminalOnlyTabOpensOneShellAndStartsNothingBesideIt() async throws {
        let transport = FakeSSHTransport()
        let session = try makeSession(transport: transport, kind: .terminal, workdir: "/srv/app")

        await session.start()
        await session.ensureWatching()
        await session.ensureMetricsStream()
        await session.refreshSpaces()

        #expect(session.status == .live)
        #expect(transport.openedPTYs.map(\.command) == [ShellLaunchCommand.launch(workdir: "/srv/app")])
        // The connection asks once which kind of system it reached. That is
        // all: no service looked for or installed, no watcher, no Herdr command.
        #expect(transport.commandsRun == ["echo %OS% $env:OS"])
        #expect(transport.execStreamCommands.isEmpty)
        #expect(transport.writtenFiles.isEmpty)
        #expect(session.spaces.failure == nil)
    }

    @Test func aHerdrTabDoesStartThingsBesideIt() async throws {
        // The counterpart of the test above: the same calls on a Herdr host
        // reach the host, so the silence there is the kind's doing.
        let transport = FakeSSHTransport()
        let session = try makeSession(transport: transport, kind: .herdr, workdir: "/srv/app")

        await session.start()
        await session.ensureWatching()
        await session.ensureMetricsStream()

        #expect(transport.openedPTYs.first?.command == HerdrLaunchCommand.launch(sessionName: nil))
        #expect(transport.openedPTYs.count + transport.structuredCommandsRun.count
            + transport.commandsRun.count + transport.execStreamCommands.count > 2)
    }

    @Test func aShellThatPrintsTheMissingHerdrMarkerIsStillAShell() async throws {
        let transport = FakeSSHTransport()
        let session = try makeSession(transport: transport, kind: .terminal)

        await session.start()
        transport.openedPTYs.last?.emit(Data("\(HerdrLaunchCommand.missingSentinel)\n".utf8))
        try? await Task.sleep(for: .milliseconds(50))

        #expect(session.status == .live)
    }

    @Test func theAppKeepsTheScrollbackOnlyWhereHerdrDoesNot() throws {
        let shell = try makeSession(transport: FakeSSHTransport(), kind: .terminal)
        let herdr = try makeSession(transport: FakeSSHTransport(), kind: .herdr)

        #expect(shell.terminal.history == .local(limit: HerdrHostSession.shellScrollbackLines))
        #expect(herdr.terminal.history == .hostOwned)
    }

    @Test func noSecondConnectionIsOpenedToWatchATerminalOnlyHost() async throws {
        let keys = KeyStore(backing: InMemoryKeychain())
        let keyID = try keys.generateEd25519(label: "watch")
        let opened = Counter()
        let center = HostAttentionCenter(
            keyStore: keys,
            knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: "TerminalOnlyHostTests.\(UUID().uuidString)")!),
            makeTransport: { opened.increment(); return FakeSSHTransport() })

        center.watch([Host(name: "jump", address: "192.0.2.9", username: "alice", keyID: keyID,
                           defaultWorkdir: "", kind: .terminal)])
        try? await Task.sleep(for: .milliseconds(80))
        #expect(opened.value == 0)

        center.watch([Host(name: "forge", address: "192.0.2.10", username: "alice", keyID: keyID,
                           defaultWorkdir: "")])
        try? await Task.sleep(for: .milliseconds(80))
        #expect(opened.value == 1)
        await center.stopAll()
    }

    // MARK: - The wizard

    @Test func aHostWithoutHerdrCanBeSavedOnceItsLoginIsProven() async throws {
        let (model, transport) = try await wizard()
        // Not before the check has run: the offer belongs to a known absence.
        #expect(!model.canUseWithoutHerdr)

        transport.structuredCommandResults = [result(""), result("/usr/bin/curl")]
        await model.discover()

        #expect(model.herdr.state == .absent(curlAvailable: true))
        #expect(model.canUseWithoutHerdr)
        #expect(model.canSaveTerminalOnly)
        #expect(!model.canContinue)
        // Choosing it is a decision, not an action on the host.
        #expect(transport.writtenFiles.isEmpty)
        #expect(!transport.commandsRun.contains { $0.contains("install") })
    }

    @Test func aHostWithUsableHerdrIsNotOfferedTheWayAroundIt() async throws {
        let (model, transport) = try await wizard()
        transport.structuredCommandResults = [result("herdr 0.10.0")]
        await model.discover()

        #expect(model.herdrReady)
        #expect(!model.canUseWithoutHerdr)
    }

    @Test func aHostThatCannotBeReachedCannotBeSavedAsTerminalOnly() async throws {
        let keys = KeyStore(backing: InMemoryKeychain())
        let id = try keys.generateEd25519(label: "wizard")
        let transport = FakeSSHTransport()
        transport.connectError = SSHTransportError.hostKeyRejected
        let connection = HostConnection(
            host: Host(name: "Test", address: "192.0.2.10", username: "alice", keyID: id, defaultWorkdir: ""),
            keyStore: keys,
            knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: "wizard.\(UUID())")!),
            transport: transport)
        let model = AddHostProvisioningModel(connection: connection)
        await model.discover()

        #expect(!model.canUseWithoutHerdr)
        #expect(!model.canSaveTerminalOnly)
    }

    // MARK: - Fixtures

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    private func result(_ output: String) -> Result<SSHCommandResult, SSHCommandExecutionError> {
        .success(.init(exitStatus: 0, stdout: Data(output.utf8), stderr: Data()))
    }

    private func makeSession(transport: FakeSSHTransport, kind: HostKind,
                             workdir: String = "") throws -> HerdrHostSession {
        let keyStore = KeyStore(backing: InMemoryKeychain())
        let keyID = try keyStore.generateEd25519(label: "terminal-only")
        let connection = HostConnection(
            host: Host(name: "jump", address: "192.0.2.10", username: "alice", keyID: keyID,
                       defaultWorkdir: workdir, kind: kind),
            keyStore: keyStore,
            knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: "TerminalOnlyHostTests.\(UUID().uuidString)")!),
            transport: transport)
        return HerdrHostSession(connection: connection, sessionName: nil)
    }

    private func wizard() async throws -> (AddHostProvisioningModel, FakeSSHTransport) {
        let keys = KeyStore(backing: InMemoryKeychain())
        let id = try keys.generateEd25519(label: "wizard")
        let transport = FakeSSHTransport()
        let connection = HostConnection(
            host: Host(name: "Test", address: "192.0.2.10", username: "alice", keyID: id, defaultWorkdir: ""),
            keyStore: keys,
            knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: "wizard.\(UUID())")!),
            transport: transport)
        await connection.connect()
        return (AddHostProvisioningModel(connection: connection), transport)
    }
}
