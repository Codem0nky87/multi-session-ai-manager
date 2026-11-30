import Foundation
import Observation

/// Installs or updates Herdr on a remote host over an already-authenticated SSH
/// connection.
///
/// The app deliberately does not detect the host's platform or architecture:
/// Herdr's official install script does that itself, so the only thing shipped
/// here is the decision of *whether* to run it and the verification of what it
/// produced. Every command is bounded (timeout + output limit) so an
/// unresponsive host cannot stall the sheet.
///
/// Trust boundary: `install()` pipes a remote script to a shell. That is Herdr's
/// documented installation method and it runs as the connecting user on a host
/// the user owns, but it is the highest-privilege action in this app — hence the
/// probe-then-confirm flow, and hence `installCommand` being the single source
/// of the string both shown to the user and sent to the host.
@MainActor
@Observable
final class HerdrInstaller {
    enum State: Equatable {
        case idle
        case probing
        /// Herdr is not installed. `curlAvailable` gates whether install is even offerable.
        case absent(curlAvailable: Bool)
        case present(version: String)
        case installing
        case ready(version: String)
        case failed(String)
    }

    /// The app requires 0.8.2 or newer; anything older is reported as a failure
    /// rather than a successful install.
    static let minimumVersion = "0.8.2"

    /// Shown in the UI *and* sent to the host — one constant so the promise and
    /// the action cannot drift apart.
    static let installCommand = "curl -fsSL https://herdr.dev/install.sh | sh"
    static let windowsInstallCommand = "powershell.exe -NoProfile -ExecutionPolicy Bypass -Command \"irm https://herdr.dev/install.ps1 | iex\""
    var platformInstallCommand: String {
        connection.provisioningCommandRunner?.isWindows == true ? Self.windowsInstallCommand : Self.installCommand
    }
    static let updateCommand = "herdr update --handoff"

    // MARK: - Sidebar agent status verbs

    /// The default sidebar rows that show the agent's state *word* beside its
    /// label ("idle · codex") instead of the icon alone. Applied only when the
    /// host has not chosen its own `ui.sidebar.agents.rows`.
    static let sidebarRowsTOML = """
        [["state_icon", "machine", "workspace", "tab"], ["state_text", "agent"]]
        """

    /// Outcome of the post-install/update sidebar configuration, surfaced in
    /// the setup UI. A failure here never fails the install itself: Herdr is
    /// installed and working either way, and the rows are a cosmetic default.
    enum SidebarOutcome: Equatable {
        case rowsAdded
        case rowsAlreadyConfigured
        case failed(String)
    }

    /// Remote script that resolves the effective config file (honouring
    /// HERDR_CONFIG_PATH and XDG_CONFIG_HOME), adds the default rows only when
    /// unset, validates with `herdr config check`, and rolls the file back if
    /// the edit broke it. Prints one `MSAM_SIDEBAR=<OUTCOME>[ detail]` line.
    static let sidebarConfigScript = """
        import os, re, subprocess, sys
        from pathlib import Path

        ROWS = '[["state_icon", "machine", "workspace", "tab"], ["state_text", "agent"]]'
        HEADER = '[ui.sidebar.agents]'
        home = Path(os.path.expanduser('~'))
        override = os.environ.get('HERDR_CONFIG_PATH', '').strip()
        xdg = os.environ.get('XDG_CONFIG_HOME', '').strip()
        if override:
            cfg = Path(override)
        elif os.name == 'nt':
            # Herdr on Windows keeps its config under %APPDATA%, not ~/.config.
            cfg = Path(os.environ.get('APPDATA') or str(home / 'AppData' / 'Roaming')) / 'herdr' / 'config.toml'
        else:
            cfg = Path(xdg or str(home / '.config')) / 'herdr' / 'config.toml'

        def check():
            try:
                r = subprocess.run(['herdr', 'config', 'check'], capture_output=True, timeout=20)
                return r.returncode == 0, (r.stdout + r.stderr).decode('utf-8', 'replace').strip()
            except Exception as exc:
                return False, str(exc)

        def emit(outcome, detail=''):
            print('MSAM_SIDEBAR=' + outcome + ((' ' + detail[:400]) if detail else ''))

        ok, message = check()
        if not ok:
            emit('CHECK_FAILED_BEFORE', message)
            sys.exit(0)
        try:
            original = cfg.read_text(encoding='utf-8') if cfg.is_file() else ''
        except OSError as exc:
            emit('ERROR', str(exc))
            sys.exit(0)

        lines = original.splitlines(keepends=True)
        in_table = False
        table_index = None
        has_rows = False
        for index, line in enumerate(lines):
            stripped = line.strip()
            if stripped.startswith('['):
                in_table = stripped == HEADER
                if in_table and table_index is None:
                    table_index = index
                continue
            if in_table and re.match(r'^rows\\s*=', stripped):
                has_rows = True
        if has_rows:
            emit('ALREADY')
            sys.exit(0)

        if table_index is not None:
            lines.insert(table_index + 1, 'rows = ' + ROWS + '\\n')
            updated = ''.join(lines)
        else:
            stanza = ('' if not original or original.endswith('\\n') else '\\n') + HEADER + '\\nrows = ' + ROWS + '\\n'
            updated = original + stanza
        try:
            cfg.parent.mkdir(parents=True, exist_ok=True)
            cfg.write_text(updated, encoding='utf-8')
        except OSError as exc:
            emit('ERROR', str(exc))
            sys.exit(0)

        ok, message = check()
        if not ok:
            try:
                cfg.write_text(original, encoding='utf-8')
                emit('CHECK_FAILED_ROLLED_BACK', message)
            except OSError as exc:
                emit('CHECK_FAILED_UNRESTORED', message + ' rollback failed: ' + str(exc))
            sys.exit(0)
        try:
            subprocess.run(['herdr', 'server', 'reload-config'], capture_output=True, timeout=20)
        except Exception:
            pass
        emit('ADDED')
        """

    /// Marker prefix on the script's single status line.
    static let sidebarMarker = "MSAM_SIDEBAR="

    /// Maps the remote script's outcome token onto a `SidebarOutcome`.
    static func parseSidebarOutcome(_ output: String) -> SidebarOutcome {
        for line in output.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix(sidebarMarker) else { continue }
            let payload = String(line.dropFirst(sidebarMarker.count))
            let token: String
            let detail: String
            if let space = payload.firstIndex(where: \.isWhitespace) {
                token = String(payload[..<space])
                detail = String(payload[payload.index(after: space)...])
            } else {
                token = payload
                detail = ""
            }
            switch token {
            case "ADDED": return .rowsAdded
            case "ALREADY": return .rowsAlreadyConfigured
            case "CHECK_FAILED_BEFORE":
                return .failed("Herdr's existing configuration already fails `herdr config check`, so the sidebar rows were left alone. Fix the config first: \(detail)")
            case "CHECK_FAILED_ROLLED_BACK":
                return .failed("The sidebar rows were added but `herdr config check` rejected them, so the config was restored unchanged: \(detail)")
            case "CHECK_FAILED_UNRESTORED":
                return .failed("`herdr config check` rejected the new sidebar rows AND the rollback failed — review \(detail)")
            default:
                return .failed("Could not configure the sidebar rows: \(detail.isEmpty ? token : detail)")
            }
        }
        return .failed("The host did not report a sidebar configuration result (python3 may be missing).")
    }

    private static let probeTimeout = Duration.seconds(15)
    /// Exposed so the live diagnostic runs the same budget the app does.
    static var probeTimeoutForDiagnostics: Duration { probeTimeout }
    /// Generous on purpose. Herdr's installer allows 20s for the release
    /// manifest plus 120s per binary download, and retries the download up to
    /// three times — so the script alone can legitimately run for six minutes
    /// before any network latency to the host. A budget that expires mid-install
    /// is worse than a slow one: the transport cannot tell a cancelled channel
    /// from a dropped one, so an early deadline surfaces as "the connection
    /// dropped" and hides the real cause.
    static let installTimeout = Duration.seconds(600)
    private static let outputLimit = 64 * 1024

    let connection: HostConnection
    private(set) var state: State = .idle
    /// Result of the post-install/update sidebar rows configuration, if one ran.
    private(set) var sidebarOutcome: SidebarOutcome?

    init(connection: HostConnection) {
        self.connection = connection
    }

    /// True only when Herdr is absent *and* the host can actually fetch the script.
    var canInstall: Bool {
        if case .absent(let curlAvailable) = state { return curlAvailable }
        return false
    }

    var canUpdate: Bool {
        if case .present = state { return true }
        return false
    }

    // MARK: - Version handling

    /// Extracts the version from `herdr --version` output (`herdr 0.8.2`).
    static func parseVersion(_ output: String) -> String? {
        for field in output.split(whereSeparator: \.isWhitespace) {
            let candidate = String(field)
            let parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) })
            else { continue }
            return candidate
        }
        return nil
    }

    /// Numeric comparison — a lexical one would rank `0.10.0` below `0.8.2`.
    static func meetsMinimum(_ version: String) -> Bool {
        func components(_ value: String) -> [Int] {
            value.split(separator: ".").map { Int($0) ?? 0 }
        }
        let lhs = components(version)
        let rhs = components(minimumVersion)
        for index in 0..<max(lhs.count, rhs.count) {
            let l = index < lhs.count ? lhs[index] : 0
            let r = index < rhs.count ? rhs[index] : 0
            if l != r { return l > r }
        }
        return true
    }

    // MARK: - Operations

    /// Reports what is on the host without changing anything.
    func probe() async {
        state = .probing
        do {
            let herdr = try await run(
                connection.provisioningCommandRunner?.isWindows == true
                    ? "if (Get-Command herdr -ErrorAction SilentlyContinue) { herdr --version }"
                    : "command -v herdr >/dev/null 2>&1 && herdr --version",
                timeout: Self.probeTimeout
            )
            if let version = Self.parseVersion(herdr.stdoutString) {
                state = .present(version: version)
                return
            }
            let curl = try await run(connection.provisioningCommandRunner?.isWindows == true
                                     ? "(Get-Command powershell.exe).Source" : "command -v curl", timeout: Self.probeTimeout)
            let curlAvailable = !curl.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            state = .absent(curlAvailable: curlAvailable)
        } catch {
            state = .failed(Self.message(for: error))
        }
    }

    func install() async {
        await perform(platformInstallCommand)
    }

    func update() async {
        await perform(Self.updateCommand)
    }

    private func perform(_ command: String) async {
        state = .installing

        // The install command's outcome is never trusted, in EITHER direction.
        //
        // Citadel's exec path does not reliably surface a remote exit status --
        // the stream simply ends and the channel closes -- so a failed command
        // can report 0. Less obviously, the reverse also happens: the installer
        // pulls a ~22 MB binary, and over a slow link (a WARP tunnel, a phone
        // connection) the channel can close before Citadel sees a clean finish,
        // so `run` THROWS while the installer on the host ran to completion.
        //
        // Treating that throw as failure is what made a host report "Herdr did
        // not install" with Herdr sitting installed on it. So a throw here is
        // recorded and verification runs anyway; only the host's own answer
        // decides.
        var installOutput = ""
        var installFailure: (any Error)?
        do {
            installOutput = Self.combinedOutput(try await run(command, timeout: Self.installTimeout))
        } catch {
            installFailure = error
        }

        let verify: SSHCommandResult
        do {
            verify = try await run("herdr --version", timeout: Self.probeTimeout)
        } catch {
            // Could not ask the host at all. If the install already failed, that
            // is the more useful error to report.
            state = .failed(Self.message(for: installFailure ?? error))
            return
        }

        guard let version = Self.parseVersion(verify.stdoutString) else {
            if let installFailure {
                state = .failed(Self.message(for: installFailure))
            } else {
                state = .failed(
                    installOutput.isEmpty
                        ? "Herdr is still not installed after running the installer."
                        : "Herdr is still not installed after running the installer. \(installOutput)"
                )
            }
            return
        }
        guard Self.meetsMinimum(version) else {
            state = .failed(
                "Installed Herdr \(version), but this app requires \(Self.minimumVersion) or newer."
            )
            return
        }
        // Fresh installs and updates both get the agent-status-verb sidebar
        // default, unless the host already chose its own rows. A failure here
        // is reported alongside success, never as a failed install: Herdr is
        // installed and working either way.
        sidebarOutcome = await configureSidebarRows()
        state = .ready(version: version)
    }

    /// Runs the sidebar rows script on the host and interprets its marker line.
    private func configureSidebarRows() async -> SidebarOutcome {
        guard let service = connection.provisioningCommandRunner else {
            return .failed("Connect and authenticate SSH to this host first.")
        }
        let isWindows = service.isWindows
        let command = HostServiceInstaller.python(Self.sidebarConfigScript, arguments: [], isWindows: isWindows)
        do {
            let result = try await service.run(command, timeout: Self.probeTimeout, outputLimit: Self.outputLimit)
            return Self.parseSidebarOutcome(result.stdoutString + result.stderrString)
        } catch {
            return .failed(Self.message(for: error))
        }
    }

    // MARK: - Plumbing

    private func run(_ command: String, timeout: Duration) async throws -> SSHCommandResult {
        guard let service = connection.provisioningCommandRunner else {
            throw HostConnection.PTYUnavailable()
        }
        return try await service.run(command, timeout: timeout, outputLimit: Self.outputLimit)
    }

    private static func combinedOutput(_ result: SSHCommandResult) -> String {
        let stderr = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
        let stdout = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderr.isEmpty { return stderr }
        if !stdout.isEmpty { return stdout }
        return "Command exited with status \(result.exitStatus)."
    }

    private static func message(for error: Error) -> String {
        if error is HostConnection.PTYUnavailable {
            return "Connect and authenticate SSH to this host first."
        }
        if let execution = error as? SSHCommandExecutionError {
            switch execution {
            case .timedOut:
                return "The host did not finish installing in time. Tap Try again — if it did finish, the check will find it."
            case .cancelled: return "Cancelled."
            case .outputLimitExceeded: return "The host produced more output than expected."
            case .ambiguousDisconnect:
                // The transport cannot distinguish a dropped channel from one it
                // cancelled at the deadline, so never assert which happened — and
                // never imply the install failed, because it may have succeeded.
                return "The connection ended before Herdr reported a result, so the install may or may not have completed. Tap Try again to check the host."
            case .invalidRequest: return "Invalid command."
            }
        }
        return SSHFailure.classify(message: String(describing: error)).userMessage
    }
}
