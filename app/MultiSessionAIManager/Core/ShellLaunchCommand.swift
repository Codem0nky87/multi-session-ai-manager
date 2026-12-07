import Foundation

/// Builds the remote command for a terminal-only host: the account's login
/// shell in the SSH PTY, and nothing else.
///
/// Nothing here looks for a program or reports one missing. A host of this
/// kind is one where the app installs nothing and expects nothing.
enum ShellLaunchCommand {
    /// sshd hands the command to the account's shell with `-c`; `exec` replaces
    /// that shell with a login one, which is interactive because its input is
    /// the PTY. `$SHELL` is unset for some accounts, hence the fallback.
    static let loginShell = #"exec "${SHELL:-/bin/sh}" -l"#

    static func launch(workdir: String) -> String {
        guard let directory = directoryArgument(workdir) else { return loginShell }
        // A folder that has gone must not cost the user the shell: stay home.
        return "cd \(directory) 2>/dev/null; \(loginShell)"
    }

    /// The working directory as one shell word, or nil for the home folder.
    /// A leading `~` is the one thing left for the shell to expand: quoted, it
    /// would name a folder called "~".
    static func directoryArgument(_ workdir: String) -> String? {
        let trimmed = workdir.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" || trimmed == "~/" { return nil }
        if trimmed.hasPrefix("~/") {
            return "\"$HOME\"/" + POSIXShell.quote(String(trimmed.dropFirst(2)))
        }
        return POSIXShell.quote(trimmed)
    }

    /// Windows has no login shell to hand over to; PowerShell is the shell the
    /// rest of the app speaks there. `-NoExit` keeps it open after the opening
    /// lines, and the account's own profile and execution policy apply: this
    /// is the user's terminal, not one of the app's bounded commands.
    static func windowsLaunch(workdir: String) -> String {
        "powershell.exe -NoLogo -NoExit -EncodedCommand " + WindowsShell.encoded(windowsScript(workdir: workdir))
    }

    static func windowsScript(workdir: String) -> String {
        var script = "$env:TERM='xterm-256color'; [Console]::OutputEncoding=New-Object System.Text.UTF8Encoding($false)"
        let trimmed = workdir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            script += "; Set-Location -LiteralPath \(WindowsShell.quote(trimmed)) -ErrorAction SilentlyContinue"
        }
        return script
    }
}
