import Foundation
import Testing
@testable import MultiSessionAIManager

@Suite struct AgentToolRegistryTests {
    @Test func registryHasOnlyTheThreeSupportedToolsInDisplayOrder() {
        let definitions = AgentToolRegistry.definitions

        #expect(definitions.map(\.id) == [.claude, .codex, .antigravity])
        #expect(definitions.map(\.displayName) == ["Claude Code", "Codex", "Antigravity"])
        #expect(Set(definitions.map(\.executable)) == ["claude", "codex", "agy"])
    }

    @Test func registryUsesDocumentedHerdrKindsAndCleanExitCommand() {
        let claude = AgentToolRegistry.definition(for: .claude)
        let codex = AgentToolRegistry.definition(for: .codex)
        let antigravity = AgentToolRegistry.definition(for: .antigravity)

        #expect(claude.herdrKinds == ["claude"])
        #expect(codex.herdrKinds == ["codex"])
        #expect(antigravity.herdrKinds == ["agy", "antigravity-cli", "antigravity"])
        #expect(claude.restartCommand == "/restart")
        #expect(codex.restartCommand == nil)
        #expect(antigravity.restartCommand == nil)
        #expect(AgentToolRegistry.definitions.allSatisfy { $0.exitCommand == "/exit" })
    }

    @Test func registryBuildsOnlyTheDocumentedResumeArguments() {
        #expect(AgentToolRegistry.definition(for: .claude).resumeArguments("conversation-1")
            == ["--resume", "conversation-1"])
        #expect(AgentToolRegistry.definition(for: .codex).resumeArguments("thread-2")
            == ["resume", "thread-2"])
        #expect(AgentToolRegistry.definition(for: .antigravity).resumeArguments("chat-3")
            == ["--conversation", "chat-3"])
    }

    @Test func macOSPublisherIdentitiesAreExactFixedArtifactValues() {
        #expect(AgentToolRegistry.definition(for: .claude).macOSPublisher == .init(
            teamIdentifier: "Q6L2SF6YDW",
            signingIdentifier: "com.anthropic.claude-code"
        ))
        #expect(AgentToolRegistry.definition(for: .codex).macOSPublisher == .init(
            teamIdentifier: "2DC432GLL2",
            signingIdentifier: "codex"
        ))
        #expect(AgentToolRegistry.definition(for: .antigravity).macOSPublisher == .init(
            teamIdentifier: "EQHXZ8M8AV",
            signingIdentifier: "cli"
        ))
    }
}

@Suite struct AgentVersionTests {
    @Test(arguments: [
        ("Claude Code v2.1.260 (native)", "2.1.260"),
        ("codex-cli 0.153.2", "0.153.2"),
        ("Antigravity CLI version 1.1.26-beta.3+arm64", "1.1.26-beta.3+arm64")
    ])
    func vendorVersionOutputIsParsed(_ output: String, _ expected: String) {
        #expect(AgentVersionParser.version(in: output) == expected)
    }

    @Test func numericComponentsAreComparedNumerically() {
        #expect(AgentVersionComparator.isNewer("2.1.10", than: "2.1.9"))
        #expect(!AgentVersionComparator.isNewer("2.1.9", than: "2.1.10"))
    }

    @Test func prereleaseOrderingIsDeterministic() {
        #expect(AgentVersionComparator.isNewer("2.1.0", than: "2.1.0-beta.10"))
        #expect(AgentVersionComparator.isNewer("2.1.0-beta.10", than: "2.1.0-beta.2"))
        #expect(!AgentVersionComparator.isNewer("2.1.0-beta.2", than: "2.1.0-beta.10"))
    }

    @Test func malformedOrUnknownVersionsNeverOfferAnUpdate() {
        #expect(AgentVersionParser.version(in: "Claude Code unknown") == nil)
        #expect(!AgentVersionComparator.isNewer("latest", than: "2.1.0"))
        #expect(!AgentVersionComparator.isNewer("2.1.1", than: "unknown"))

        let unknownLatest = AgentToolVersion(
            tool: .claude,
            installed: "2.1.0",
            latest: nil,
            channel: "latest",
            method: .native,
            executablePath: "/Users/alice/.local/bin/claude",
            error: "latest lookup failed"
        )
        #expect(!unknownLatest.isUpdateAvailable)
    }

    @Test(arguments: [
        ("homebrew", AgentInstallMethod.homebrew),
        ("homebrew-cask", AgentInstallMethod.homebrewCask),
        ("npm", AgentInstallMethod.npm),
        ("pnpm", AgentInstallMethod.pnpm),
        ("bun", AgentInstallMethod.bun),
        ("native", AgentInstallMethod.native),
        ("ambiguous", AgentInstallMethod.ambiguous),
        ("something-new", AgentInstallMethod.unknown)
    ])
    func installationOwnerMarkersAreParsed(_ marker: String, _ expected: AgentInstallMethod) {
        #expect(AgentInstallMethod.parse(marker) == expected)
    }
}

@Suite struct AgentToolVersionProbeTests {
    @Test func releaseEndpointsAreFixedVendorSources() {
        #expect(AgentToolReleaseSources.claudeNativeLatest
            == "https://downloads.claude.ai/claude-code-releases/latest")
        #expect(AgentToolReleaseSources.codexNativeLatest
            == "https://releases.openai.com/codex/channels/latest")
        #expect(AgentToolReleaseSources.antigravityManifestBase
            == "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests")
    }

    @Test func probeCommandsAreMarkerDelimitedAndNetworkBounded() {
        for tool in AgentToolID.allCases {
            let command = AgentToolVersionProbe.command(for: tool)
            let definition = AgentToolRegistry.definition(for: tool)

            #expect(command.contains("MSAM_TOOL_BEGIN:\(tool.rawValue)"))
            #expect(command.contains("MSAM_TOOL_END:\(tool.rawValue)"))
            #expect(command.contains("command -v \(definition.executable)"))
            #expect(command.contains("--connect-timeout 8"))
            #expect(command.contains("--max-time 20"))
        }
    }

    @Test func ownerSpecificLookupsDoNotSilentlySwitchChannels() {
        let codex = AgentToolVersionProbe.command(for: .codex)

        #expect(codex.contains("brew list --formula --versions codex"))
        #expect(codex.contains("brew list --cask --versions codex"))
        #expect(codex.contains("brew info --formula --json=v2 codex"))
        #expect(codex.contains("brew info --cask --json=v2 codex"))
        #expect(codex.contains("npm view @openai/codex version"))
        #expect(codex.contains("pnpm view @openai/codex version"))
        #expect(codex.contains("bun pm view @openai/codex version"))
        #expect(codex.contains("npm prefix -g"))
        #expect(codex.contains("detected owner does not own the selected executable"))
        #expect(codex.contains(AgentToolReleaseSources.codexNativeLatest))
    }

    @Test func unownedExecutablesAreNativeOnlyAtTheFixedPerUserLauncherPath() {
        for tool in AgentToolID.allCases {
            let command = AgentToolVersionProbe.command(for: tool)
            let executable = AgentToolRegistry.definition(for: tool).executable

            #expect(command.contains("native_path=\"$HOME/.local/bin/\(executable)\""))
            #expect(command.contains("error='installation owner is unknown'"))
        }
        #expect(AgentToolVersionProbe.command(for: .claude)
            .contains("$HOME/.local/share/claude/versions"))
        // Codex's own install is a launcher in ~/.local/bin that leads to a
        // file of the account's, outside any package manager's tree. The rule
        // used to end in `[ -d ~/.codex ] || [ ! -d ~/.codex ]`, true for every
        // Codex found anywhere, so each npm install had two owners and read
        // "ambiguous": the app never offered to update one.
        let codex = AgentToolVersionProbe.command(for: .codex)
        #expect(codex.contains(#"case "$(resolve_path "$native_path")" in */node_modules/*) false ;;"#))
        #expect(!codex.contains(#"[ ! -d "$HOME/.codex" ]"#))
        // Only Antigravity, which has no fixed launcher, takes whichever one was found.
        let fallback = #"if [ ! -x "$native_path" ] && [ -n "$tool_path" ]; then native_path="$tool_path"; fi"#
        #expect(!codex.contains(fallback))
        #expect(!AgentToolVersionProbe.command(for: .claude).contains(fallback))
        #expect(AgentToolVersionProbe.command(for: .antigravity).contains(fallback))
        #expect(AgentToolVersionProbe.command(for: .antigravity)
            .contains("[ -x \"$native_path\" ]"))
    }

    @Test func npmOwnsALauncherByWhereItLeadsNotByItsName() {
        let codex = AgentToolVersionProbe.command(for: .codex)
        // A link in ~/.local/bin to npm's launcher is npm's; npm's launcher
        // pointed at a copy shared by every account is not.
        #expect(codex.contains("npm root -g"))
        #expect(codex.contains(#""$(resolve_path "$npm_root/@openai/codex")"/*) owner_path="$tool_path" ;;"#))
        #expect(codex.contains("*/lib/node_modules/'@openai/codex'/*)"))
        #expect(codex.contains(#"[ ! -w "$candidate/lib/node_modules" ]"#))
        #expect(codex.contains("method=npm-shared"))
        #expect(codex.contains("npm|npm-shared) latest_raw=$(npm view @openai/codex version"))
        // Antigravity is not an npm package: the question is never put for it.
        #expect(AgentToolVersionProbe.command(for: .antigravity).contains("if [ -n '' ]; then\n    resolved_tool="))
    }

    @Test func aSharedInstallIsReadWithItsFolderAndItsNpm() throws {
        let output = """
        MSAM_TOOL_BEGIN:codex
        installed=0.174.0
        latest=0.175.0
        method=npm-shared
        channel=latest
        path=/home/casey/.npm-global/bin/codex
        prefix=/usr
        npm=/usr/bin/npm
        error=
        MSAM_TOOL_END:codex
        """
        let version = try AgentToolVersionProbe.parse(output, tool: .codex)
        #expect(version.method == .npmShared)
        #expect(version.sharedPrefix == "/usr")
        #expect(version.sharedNPM == "/usr/bin/npm")
        #expect(version.isUpdateAvailable)
        #expect(AgentInstallMethod.parse("npm-shared") == .npmShared)

        // The Windows service answers in JSON and knows no shared installs.
        let windows = try JSONDecoder().decode(AgentToolVersion.self, from: Data(
            #"{"tool":"codex","installed":"1.0.0","latest":"1.0.0","channel":"latest","method":"npm","executablePath":"C:/x","error":null}"#.utf8))
        #expect(windows.sharedPrefix == nil && windows.sharedNPM == nil)
    }

    @Test func theAdministratorsCommandNamesTheSharedCopyAndNothingElse() {
        func version(_ method: AgentInstallMethod = .npmShared, tool: AgentToolID = .codex,
                     prefix: String? = "/usr", npm: String? = "/usr/bin/npm") -> AgentToolVersion {
            .init(tool: tool, installed: "0.174.0", latest: "0.175.0", channel: "latest", method: method,
                  executablePath: "/usr/local/bin/codex", error: nil, sharedPrefix: prefix, sharedNPM: npm)
        }
        #expect(AgentSharedInstallUpdate.command(for: version())
            == "sudo '/usr/bin/npm' install --global --prefix '/usr' '@openai/codex@latest'")
        #expect(AgentSharedInstallUpdate.command(for: version(tool: .claude))
            == "sudo '/usr/bin/npm' install --global --prefix '/usr' '@anthropic-ai/claude-code@latest'")
        // Only a shared install has one: every other kind is the host service's to update.
        #expect(AgentSharedInstallUpdate.command(for: version(.npm)) == nil)
        #expect(AgentSharedInstallUpdate.command(for: version(.native)) == nil)
        #expect(AgentSharedInstallUpdate.command(for: version(tool: .antigravity)) == nil)
        // What the host says is a path, or there is no command.
        #expect(AgentSharedInstallUpdate.command(for: version(prefix: nil)) == nil)
        #expect(AgentSharedInstallUpdate.command(for: version(prefix: "usr")) == nil)
        #expect(AgentSharedInstallUpdate.command(for: version(prefix: "/usr\nrm -rf /")) == nil)
        #expect(AgentSharedInstallUpdate.command(for: version(npm: "npm")) == nil)
        // And it stays one word however it is spelt.
        #expect(AgentSharedInstallUpdate.command(for: version(prefix: "/opt/it's shared; reboot"))
            == #"sudo '/usr/bin/npm' install --global --prefix '/opt/it'\''s shared; reboot' '@openai/codex@latest'"#)
    }

    @Test func markerParserIgnoresShellNoiseAndPreservesSpacesInPaths() throws {
        let output = """
        Last login: today
        shell plugin chatter
        MSAM_TOOL_BEGIN:claude
        installed=2.1.260
        latest=2.1.261
        method=native
        channel=latest
        path=/Users/Alice Smith/.local/bin/claude
        error=
        MSAM_TOOL_END:claude
        ignored trailing output
        """

        let version = try AgentToolVersionProbe.parse(output, tool: .claude)
        #expect(try AgentToolVersionProbe.parse(output.replacingOccurrences(of: "\n", with: "\r\n"), tool: .claude) == version)

        #expect(version == AgentToolVersion(
            tool: .claude,
            installed: "2.1.260",
            latest: "2.1.261",
            channel: "latest",
            method: .native,
            executablePath: "/Users/Alice Smith/.local/bin/claude",
            error: nil
        ))
        #expect(version.isUpdateAvailable)
    }

    @Test func absentExecutablesAndFailedLatestLookupsStayExplicit() throws {
        let missing = try AgentToolVersionProbe.parse("""
        MSAM_TOOL_BEGIN:codex
        installed=
        latest=
        method=unknown
        channel=
        path=
        error=not installed
        MSAM_TOOL_END:codex
        """, tool: .codex)
        #expect(missing.installed == nil)
        #expect(missing.latest == nil)
        #expect(missing.method == .unknown)
        #expect(missing.error == "not installed")
        #expect(!missing.isUpdateAvailable)

        let failedLatest = try AgentToolVersionProbe.parse("""
        MSAM_TOOL_BEGIN:antigravity
        installed=1.1.26
        latest=
        method=native
        channel=latest
        path=/Users/alice/.local/bin/agy
        error=latest lookup failed
        MSAM_TOOL_END:antigravity
        """, tool: .antigravity)
        #expect(failedLatest.installed == "1.1.26")
        #expect(failedLatest.latest == nil)
        #expect(failedLatest.error == "latest lookup failed")
        #expect(!failedLatest.isUpdateAvailable)
    }

    @Test func aDifferentToolsMarkersCannotBeSubstituted() {
        #expect(throws: AgentToolVersionProbeError.missingMarkers(.claude)) {
            try AgentToolVersionProbe.parse("""
            MSAM_TOOL_BEGIN:codex
            installed=1.0.0
            MSAM_TOOL_END:codex
            """, tool: .claude)
        }
    }

    @Test func fetchUsesTheBoundedSSHRunner() async throws {
        let transport = FakeSSHTransport()
        let service = SSHService(
            host: Host(name: "h", address: "192.0.2.9", username: "alice",
                       keyID: "key", defaultWorkdir: "/home/alice"),
            transport: transport,
            knownHosts: KnownHostsStore(defaults: UserDefaults(suiteName: #function)!)
        )
        try await service.connect(key: SSHKeyMaterial(ed25519Seed: Data(repeating: 1, count: 32))) {
            _, _ in true
        }
        transport.structuredCommandResults = [.success(.init(
            exitStatus: 0,
            stdout: Data("""
            MSAM_TOOL_BEGIN:codex
            installed=0.153.1
            latest=0.153.2
            method=native
            channel=latest
            path=/home/alice/.local/bin/codex
            error=
            MSAM_TOOL_END:codex
            """.utf8),
            stderr: Data()
        ))]

        let result = try await AgentToolVersionProbe.fetch(.codex, using: service)

        #expect(result.installed == "0.153.1")
        let request = try #require(transport.structuredCommandsRun.last)
        #expect(request.timeout == AgentToolVersionProbe.timeout)
        #expect(request.outputLimit == AgentToolVersionProbe.outputLimit)
    }
}
