import Foundation

/// The command an administrator runs to update a tool that every account on a
/// host shares: an npm install in a tree the account cannot write to.
///
/// The host service never runs it. It has no root and is given none, so a
/// shared copy is the one install it refuses outright. The app shows this
/// command in a terminal sheet, where `sudo` asks for the password itself: it
/// is typed there and goes nowhere else.
enum AgentSharedInstallUpdate {
    /// Nil unless the probe found a shared install and said where it lives.
    static func command(for version: AgentToolVersion) -> String? {
        guard version.method == .npmShared,
              let package = package(for: version.tool),
              let prefix = version.sharedPrefix, isPlainAbsolutePath(prefix),
              let npm = version.sharedNPM, isPlainAbsolutePath(npm) else { return nil }
        return [
            "sudo", POSIXShell.quote(npm), "install", "--global",
            "--prefix", POSIXShell.quote(prefix), POSIXShell.quote(package + "@latest")
        ].joined(separator: " ")
    }

    /// The npm package a tool ships as; nil for a tool npm does not carry.
    static func package(for tool: AgentToolID) -> String? {
        switch tool {
        case .claude: "@anthropic-ai/claude-code"
        case .codex: "@openai/codex"
        case .antigravity: nil
        }
    }

    /// The folder and the npm path are the host's words. They are quoted
    /// before they reach a shell, and before that held to what a path is:
    /// absolute, on one line, with nothing in it a terminal would act on.
    static func isPlainAbsolutePath(_ value: String) -> Bool {
        value.hasPrefix("/") && value.count <= 1024
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
