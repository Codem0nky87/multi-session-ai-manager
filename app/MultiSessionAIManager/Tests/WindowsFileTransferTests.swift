import Foundation
import Testing
@testable import MultiSessionAIManager

/// Host to iPad file transfer on a Windows host: nothing of the Unix setup or
/// the Unix watch can run there, so each has a Windows counterpart.
@Suite struct WindowsOutboxWatchTests {

    private func script(of command: String) throws -> String {
        let encoded = try #require(command.split(separator: " ").last)
        let data = try #require(Data(base64Encoded: String(encoded)))
        return try #require(String(data: data, encoding: .utf16LittleEndian))
    }

    @Test func theWatchIsTheBundledScriptForThisTab() throws {
        let command = try RemoteFileDownload.windowsWatchCommand(identity: "Tab 7/A")
        #expect(command.hasPrefix("powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "))
        let script = try script(of: command)
        // The identity names a file on the host, so only plain characters reach it.
        #expect(script.contains("\n$identity='tab7a'\n"))
        #expect(script.contains("\"watch-$identity.pid\""))
        #expect(script.contains("[Console]::OpenStandardOutput()"))
        #expect(!script.contains("tail "))
        #expect(!script.contains("$HOME"))
    }

    @Test func theWatchFitsOnTheCommandLineWindowsAllows() throws {
        // cmd.exe takes 8191 characters, and the script travels encoded at
        // nearly three times its length. Comments are what would not fit.
        let command = try RemoteFileDownload.windowsWatchCommand(identity: String(repeating: "a", count: 64))
        #expect(command.count < 7000, "\(command.count) characters")
    }

    @Test func commentsAndIndentationAreLeftBehind() {
        let script = "# says what it is\n$a = 1\n    # indented remark\n    if ($a) { 'x' }\n\n"
        #expect(RemoteFileDownload.compactPowerShell(script) == "$a = 1\nif ($a) { 'x' }")
    }

    @Test func onlyAPathOnADriveIsTakenFromAWindowsHost() {
        #expect(RemoteFileDownload.isAcceptable("C:\\Users\\alice\\notes.txt", windows: true))
        #expect(RemoteFileDownload.isAcceptable("d:\\work\\a b\\plan.md", windows: true))
        // The host's file transfer cannot name a share by its server.
        #expect(!RemoteFileDownload.isAcceptable("\\\\server\\share\\notes.txt", windows: true))
        #expect(!RemoteFileDownload.isAcceptable("notes.txt", windows: true))
        #expect(!RemoteFileDownload.isAcceptable("/home/alice/notes.txt", windows: true))
        // And a Unix host is asked what it always was.
        #expect(RemoteFileDownload.isAcceptable("/home/alice/notes.txt"))
        #expect(!RemoteFileDownload.isAcceptable("C:\\Users\\alice\\notes.txt"))
    }

    @Test func aWindowsPathShowsItsFileNameAndType() {
        let file = IncomingFile(remotePath: "C:\\Users\\alice\\My Files\\v1.2\\Report.Final.PDF", data: Data())
        #expect(file.displayName == "Report.Final.PDF")
        #expect(file.fileExtension == "pdf")
        // A folder with a dot in its name is not the file's type.
        #expect(IncomingFile(remotePath: "C:\\work\\v1.2\\Makefile", data: Data()).fileExtension == "")
        let unix = IncomingFile(remotePath: "/home/alice/archive.tar.gz", data: Data())
        #expect(unix.displayName == "archive.tar.gz")
        #expect(unix.fileExtension == "gz")
    }
}

@Suite @MainActor struct WindowsFileTransferSessionTests {

    private func makeLiveSession(transport: FakeSSHTransport) async throws -> HerdrHostSession {
        transport.commandResponses["echo %OS% $env:OS"] = "Windows_NT"
        let keyStore = KeyStore(backing: InMemoryKeychain())
        let keyID = try keyStore.generateEd25519(label: "windows-transfer")
        let session = HerdrHostSession(
            connection: HostConnection(
                host: Host(name: "win", address: "192.0.2.31",
                           username: "alice", keyID: keyID, defaultWorkdir: ""),
                keyStore: keyStore,
                knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: "msam.wintransfer.\(UUID())")!),
                transport: transport
            ),
            sessionName: nil,
            watchIdentity: "tab-one"
        )
        await session.start()
        #expect(session.status == .live)
        return session
    }

    @Test func aWindowsTabWatchesOnAChannelWithoutATerminal() async throws {
        // A Windows pseudo-console redraws what a program prints and wraps a
        // long path at the terminal's width, so the watch must not have one.
        let transport = FakeSSHTransport()
        let session = try await makeLiveSession(transport: transport)

        await session.ensureWatching()

        let watch = try RemoteFileDownload.windowsWatchCommand(identity: "tab-one")
        #expect(transport.execStreamCommands.filter { $0 == watch }.count == 1)
        let unix = RemoteFileDownload.watchCommand(identity: "tab-one")
        #expect(!transport.openedPTYs.contains { $0.command == unix })
    }

    @Test func aFileQueuedOnAWindowsHostIsFetchedByItsDrivePath() async throws {
        let transport = FakeSSHTransport()
        let session = try await makeLiveSession(transport: transport)
        await session.ensureWatching()
        let watch = try RemoteFileDownload.windowsWatchCommand(identity: "tab-one")
        let channel = try #require(transport.openedPTYs.first { $0.command == watch })
        transport.remoteFiles["C:/Users/alice/My Files/notes.txt"] = Data("hello".utf8)

        // The watch's keep-alive line, a path split across two reads, and
        // something that is no path on a drive.
        channel.emit(Data("\nC:\\Users\\alice\\My Fi".utf8))
        channel.emit(Data("les\\notes.txt\n/etc/passwd\n".utf8))
        try await Task.sleep(for: .milliseconds(100))

        let path = try #require(session.takeNextIncomingPath())
        #expect(path == "C:\\Users\\alice\\My Files\\notes.txt")
        #expect(session.takeNextIncomingPath() == nil)

        let file = try await session.fetchIncoming(path)
        #expect(file.data == Data("hello".utf8))
        #expect(file.displayName == "notes.txt")
        // Asked of the host with forward slashes, which its file transfer takes.
        #expect(transport.readPaths == ["C:/Users/alice/My Files/notes.txt"])
    }
}

/// A catalogue that knows nothing, so no test reaches GitHub.
private struct QuietCatalogue: PluginCatalogueFetching {
    func search(_ query: String) async throws -> [CataloguePlugin] { [] }
    func pluginSources(in fullName: String) async throws -> [String] { [fullName] }
    func pictureNeed(of source: String) async -> PluginPictureNeed? { nil }
}

@Suite @MainActor struct WindowsPluginManagerTests {

    private let viewer = InstalledPlugin(
        pluginID: "herdr-file-viewer", name: "herdr-file-viewer", version: "1.18.0", description: "",
        enabled: true, originRepository: "smarzban/herdr-file-viewer")

    private func makeModel(windows: Bool) async -> (HerdrPluginManagerModel, FakeSSHTransport) {
        let transport = FakeSSHTransport()
        if windows { transport.commandResponses["echo %OS% $env:OS"] = "Windows_NT" }
        let keyStore = KeyStore(backing: InMemoryKeychain())
        let keyID = (try? keyStore.generateEd25519(label: "plugins")) ?? "k"
        let connection = HostConnection(
            host: Host(name: "h", address: "192.0.2.32", username: "alice",
                       keyID: keyID, defaultWorkdir: ""),
            keyStore: keyStore,
            knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: "msam.winplugins.\(UUID())")!),
            transport: transport
        )
        await connection.connect()
        return (HerdrPluginManagerModel(connection: connection, catalogue: QuietCatalogue()), transport)
    }

    private func answers(_ lines: [String]) -> [Result<SSHCommandResult, SSHCommandExecutionError>] {
        lines.map { .success(SSHCommandResult(exitStatus: 0, stdout: Data($0.utf8), stderr: Data())) }
    }

    /// What a command sent to a Windows host says once decoded, down to the
    /// Python it carries.
    private func plain(_ command: String) -> String {
        guard let encoded = command.split(separator: " ").last,
              let data = Data(base64Encoded: String(encoded)),
              let script = String(data: data, encoding: .utf16LittleEndian) else { return command }
        return script
    }

    private let location = #"MSAM_SOFTWARE={"path":"C:\\Users\\alice\\.local\\libexec\\msam-host-software\\x\\software.py","present":true}"#

    private func status(_ state: String) -> String {
        #"MSAM_SOFTWARE={"plugins":[{"pluginID":"herdr-file-viewer","actions":[{"id":"msam-file-transfer","state":"\#(state)","detail":"File transfer command is not configured."}]}]}"#
    }

    @Test func fileTransferOnAWindowsHostIsSetUpByTheHostHelper() async {
        let (model, transport) = await makeModel(windows: true)
        transport.structuredCommandResults = answers([
            location, status("missing"),
            location, #"MSAM_SOFTWARE={"transfer":{"state":"ready","detail":"Key bindings verified on this host.","id":"msam-file-transfer","keys":"bound","configPath":"C:\\Users\\alice\\AppData\\Roaming\\herdr\\plugins\\config\\herdr-file-viewer\\config.toml"}}"#,
            location, status("ready"),
        ])

        await model.configureFileTransfer(for: viewer)

        #expect(model.errorMessage == nil)
        #expect(model.noticeMessage?.hasPrefix("Ready") == true)
        #expect(model.actionStatus("msam-file-transfer", pluginID: "herdr-file-viewer")?.isReady == true)
        let sent = transport.commandsRun.map(plain)
        #expect(sent.contains { $0.contains("'file-transfer'") })
        // None of the Unix setup: it is shell script and does harm on Windows.
        #expect(sent.allSatisfy { !$0.contains("$HOME") && !$0.contains("mkdir -p") && !$0.contains("chmod") })
        #expect(transport.writtenFiles.keys.allSatisfy { !$0.hasSuffix("msam-send") })
        await model.connection.disconnect()
    }

    @Test func aWindowsSetupThatTheHostRefusesSaysWhy() async {
        let (model, transport) = await makeModel(windows: true)
        var results = answers([location, status("missing"), location])
        results.append(.success(SSHCommandResult(
            exitStatus: 1,
            stdout: Data(#"MSAM_SOFTWARE={"error":"The file viewer already has an open command, so it was left alone: C:\\x\\config.toml"}"#.utf8),
            stderr: Data())))
        transport.structuredCommandResults = results

        await model.configureFileTransfer(for: viewer)

        #expect(model.errorMessage?.contains("already has an open command") == true)
        #expect(model.noticeMessage == nil)
        await model.connection.disconnect()
    }

    // MARK: - Installing a plugin that builds with a script of its own

    private let empty = #"{"result":{"plugins":[]}}"#
    private let installed = #"{"result":{"plugins":[{"plugin_id":"thing","name":"thing","source":{"kind":"github","owner":"owner","repo":"thing","resolved_commit":"abc123"}}]}}"#
    private let unixLocation = #"MSAM_SOFTWARE={"path":"/home/alice/.local/libexec/msam-host-software/test/software.py","present":true}"#
    private let setup = #"MSAM_SOFTWARE={"plugins":[]}"#

    private func plan(deferred: [String]) -> String {
        let tools = deferred.map { "\"\($0)\"" }.joined(separator: ",")
        return #"MSAM_SOFTWARE={"source":"owner/thing","ref":"abc123","pluginID":"thing","dependencies":[{"tool":"git","status":"present"}],"deferred":[\#(tools)]}"#
    }

    @Test func aPluginThatInstallsAtOnceIsNeverMadeToWaitForBuildTools() async {
        // The file viewer is written in Rust and downloads a ready-made
        // program. The host used to be made to install a compiler and Rust
        // first, which on Windows is Visual Studio's build tools.
        let (model, transport) = await makeModel(windows: false)
        transport.structuredCommandResults = answers([
            unixLocation, plan(deferred: ["cc", "cargo", "rustc"]),
            empty, "Installed", installed, unixLocation, setup,
        ])

        await model.install(source: "owner/thing", ref: nil)

        #expect(model.errorMessage == nil)
        #expect(model.isInstalled("owner/thing"))
        #expect(!transport.commandsRun.contains { $0.contains("'--toolchain'") })
        #expect(transport.commandsRun.filter { $0.contains("plugin install owner/thing") }.count == 1)
        await model.connection.disconnect()
    }

    @Test func aFailedInstallGetsItsBuildToolsAndASecondTry() async {
        let (model, transport) = await makeModel(windows: false)
        transport.structuredCommandResults = answers([
            unixLocation, plan(deferred: ["cargo", "rustc"]),
            empty, "plugin build failed: cargo was not found", empty,
            unixLocation, plan(deferred: []),
            empty, "Installed", installed, unixLocation, setup,
        ])

        await model.install(source: "owner/thing", ref: "main")

        #expect(model.errorMessage == nil)
        #expect(model.isInstalled("owner/thing"))
        let commands = transport.commandsRun
        let installs = commands.indices.filter { commands[$0].contains("plugin install owner/thing") }
        let toolchain = commands.indices.filter { commands[$0].contains("'--toolchain'") }
        #expect(installs.count == 2)
        #expect(toolchain.count == 1)
        if let first = installs.first, let asked = toolchain.first, let second = installs.last {
            #expect(first < asked && asked < second, "build tools only after the first install failed")
            // Prepared again with what the person asked for, so the branch stays the one updates follow.
            #expect(commands[asked].contains("'--ref'") && commands[asked].contains("'main'"))
        }
        await model.connection.disconnect()
    }

    @Test func whenBuildToolsCannotBeInstalledBothReasonsAreShown() async {
        let (model, transport) = await makeModel(windows: false)
        var results = answers([
            unixLocation, plan(deferred: ["cc", "cargo", "rustc"]),
            empty, "plugin build failed: no release for this platform", empty,
            unixLocation,
        ])
        results.append(.success(SSHCommandResult(
            exitStatus: 1,
            stdout: Data(#"MSAM_SOFTWARE={"error":"Install the Visual Studio C++ build tools on this Windows host, then retry. It cannot be installed from here: this host has no winget."}"#.utf8),
            stderr: Data())))
        results += answers([empty, unixLocation, setup])
        transport.structuredCommandResults = results

        await model.install(source: "owner/thing", ref: nil)

        let message = model.errorMessage ?? ""
        #expect(message.contains("no release for this platform"), "what Herdr said: \(message)")
        #expect(message.contains("cc, cargo, rustc"))
        #expect(message.contains("this host has no winget"))
        #expect(transport.commandsRun.filter { $0.contains("plugin install owner/thing") }.count == 1)
        #expect(!model.isBusy)
        await model.connection.disconnect()
    }

    @Test func anInstallThatFailsWithNothingLeftOutIsNotTriedAgain() async {
        let (model, transport) = await makeModel(windows: false)
        transport.structuredCommandResults = answers([
            unixLocation, plan(deferred: []),
            empty, "plugin build failed: the script exited 1", empty,
            empty, unixLocation, setup,
        ])

        await model.install(source: "owner/thing", ref: nil)

        #expect(model.errorMessage?.contains("the script exited 1") == true)
        #expect(!transport.commandsRun.contains { $0.contains("'--toolchain'") })
        #expect(transport.commandsRun.filter { $0.contains("plugin install owner/thing") }.count == 1)
        await model.connection.disconnect()
    }
}
