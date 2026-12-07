# Host setup

A host is the machine that runs Herdr. The app needs three things from it: a
reachable SSH endpoint, an account it can authenticate as, and `herdr` on that
account's login PATH.

## Adding a host

**⚙︎ → Manage Hosts → +**. Required fields:

| Field | Notes |
|---|---|
| Name | Label only; shown on the tab |
| Address | Hostname or IP |
| Port | Defaults to 22 |
| Username | The account Herdr runs as |
| Key | Generate on-device, or import an OpenSSH private key |

A default working directory is optional. **Browse remote folders…** opens an
authenticated remote explorer using SSH commands. No SFTP subsystem is required.
The explorer starts in the remote home directory when no workdir is set.
Navigate folders, go up or use the breadcrumbs, then tap **Use this folder**.
Linked directories are navigable. The selected path is retained when
moving back and forward through the wizard.

The add-host wizard has four steps:

1. **Connection details** — enter the fields above, generate or import a key,
   and use **Install key on host…** for one-time password-based installation.
   With no key selected, that action generates one before opening the installer.
   Required fields must be valid before **Next** becomes available.
2. **Herdr and host services** — connect and automatically discover Herdr first.
   If absent, **Install Herdr** runs the displayed official installer and verifies
   the result. An older unsupported version must be updated. After a successful
   install or update, the agent-status-verb sidebar default (`state_text` rows)
   is applied to the host's effective Herdr config when unset, validated with
   `herdr config check`, and rolled back if rejected; a failure there is shown
   as a warning and never fails the install. Only then can
   **Install or Check Services** install hardware metrics and verify or repair
   the background updater. Linux and macOS setup uploads use SSH commands and
   do not require SFTP. Errors and required host-side actions remain visible;
   **Next** requires successful setup, or an explicit **Continue without
   Background Updater** choice after a service failure. Skipped setup is saved
   with the existing degraded-capability warning, never as ready.
3. **Updater settings and session restore** — choose the persisted macOS
   downloaded-app approval policy, inspect detected agent integrations, and
   optionally enable or repair them. The updater processes explicitly queued
   updates; this step does not claim to schedule automatic daily installation.
4. **Summary** — review the connection and workdir, then save the host with its
   verified updater readiness and selected approval policy.

**Back** retains the draft; returning to connection details closes the setup
connection and the next attempt checks the current endpoint again. Cancelling
the wizard cancels outstanding setup work and closes its SSH connection.

### A host without Herdr (terminal only)

Some machines are wanted only for a shell and for port forwards: a server
where nothing may be installed, a jump box, an appliance. On step 2, once the
SSH connection is up and Herdr is not usable there (not installed, too old, or
its check failed), **Use without Herdr** goes straight to the summary and
saves the host as *terminal only*. The host services and session-restore steps
are skipped, and the Herdr setup sheet that follows a new host is not opened.

What such a host is:

- **Its tab is the account's login shell**, started in the default working
  directory when one is set (`~` and `~/…` mean the home folder; a folder that
  has gone leaves the shell at home). On Windows it is PowerShell. The key bar,
  selection and copy, links, voice input and sending a file work as in any tab.
- **Nothing is installed and nothing is started beside the tab.** Connecting
  runs one read-only check of which system answered and then the shell: no
  host service, no outbox watcher, no second connection for attention, no
  Herdr command. Sending a file creates `~/.msam/uploads` at that moment, on
  that action only.
- **The app keeps the scrollback** (10,000 lines), because there is no Herdr
  to keep it. A full-screen program draws on the alternate screen, as in any
  terminal, and has no app scrollback while it runs.
- **A shell does not survive a lost connection.** After a drop, or after
  `exit`, the tab reconnects into a new shell; what ran in the old one is gone.
- **Port forwarding and the in-app browser through a forward** work as on any
  host. A forward through a hop still needs an SSH client on the host.
- **What needs Herdr or the host service is not shown** for it: the metrics
  bar and provider pills, the attention pill, browser spaces, the spaces rows
  of the iPhone drawer, the session name in *Open Host*, and the Host Service,
  AI Agents and Plugins sections of the host editor. Apple Intelligence's pane
  and tab actions answer that the host is terminal only.

**Edit host → Herdr → Set up Herdr** turns a terminal-only host into a Herdr
host later: it runs the wizard's Herdr, services and session-restore steps for
the saved host, and its **Save Host** updates that host. Tabs open on it start
Herdr the next time they are shown. Herdr installed on the host by other means
changes nothing until then.

### Windows hosts

A Windows host needs OpenSSH Server, and an account to connect as that is in
the Administrators group. Step 2 sets up two things on it.

**Python.** The host services are written in Python, and Windows does not come
with it. When a Windows host has no Python 3.9 or newer, step 2 lists
installing it first, shows the command, and runs it when you tap
**Install Python**:

| Host | Command |
|---|---|
| A client edition with the Microsoft Store | `winget install 9NQ7512CXL7T` (the Python install manager from the Store), then `py install default` |
| A server, or a client without the Store | `winget install --id Python.Python.3.14 --scope machine` |
| No `winget` | None: install Python 3.14 from python.org at the host, for all users and on PATH, then **Check Again** |

Both commands carry the switches that stop `winget` from asking questions,
since nobody is at the host to answer. If a command fails it stays on screen,
so it can be run at the host itself; **Check Again** then finds the Python it
installed.

**The host service.** It is a Windows service named `MSAMHostAgent` that runs
as SYSTEM, starts with the machine and is restarted after a crash. SYSTEM is
the one account Windows starts a service under without being given a
password, so the wizard creates the service itself and nothing has to be typed
at the host.

Everything the service does is for the account you connect as: its Herdr
sessions, its agent tools, its sign-ins. Setup writes that account down in
`.local\state\msam-host-agent\account.json` under its profile, and the service
takes on that profile when it starts, in place of SYSTEM's own. Files it
creates there belong to SYSTEM; the account can use them as it uses the rest
of its profile.

Creating a service takes an administrator. When the account you connect as is
not one, setup says so and changes nothing. See
[the security model](security.md#on-windows-the-host-service-runs-as-system)
for what running as SYSTEM means.

A host set up by a build before 2026-11-19 has the service under the account
itself, created by hand with that account's password. It keeps working and is
left as it is.

## Installing AI agent CLIs

In **Manage Hosts → Edit host → AI Agent CLIs**, select **Manage AI agent CLIs**.
MSAM checks Codex, Claude Code, and Antigravity on that host using their version
commands. **Install** is available for missing tools. Dependencies are checked,
the official native installer is downloaded over HTTPS, and the installed CLI
must return a valid version before the app reports success. Existing working
installations are kept; a broken existing installation is reported for repair.
Sign in by opening the installed CLI in a host terminal.

Installation instructions follow the official [Codex](https://learn.chatgpt.com/docs/codex/cli),
[Claude Code](https://code.claude.com/docs/en/setup), and
[Antigravity](https://www.antigravity.google/docs/cli/install/) documentation.
The software helper runs under the host's SSH account using the Python 3.9+
runtime already required by host setup. It is uploaded on demand, so these
controls do not require a metrics daemon update.

### A tool installed once for every account

On a host with several accounts an administrator may install a tool once for
all of them (`sudo npm install --global --prefix /usr @openai/codex`), with
each account's own launcher pointing at that copy. The app shows such a tool
with *Shared by every account* and the folder it is installed under.

**Upgrade** then does not ask the host service, which has no right to change
that copy. It shows the administrator's command and runs it in a terminal in
the app when you tap **Update as Administrator**: `sudo` asks for your
password there, the app does not keep it, and the update is for everyone on
the host. Your account needs to be allowed to use `sudo`. Afterwards the app
reads the installed version again and, if it is newer, offers the usual
re-launch of that tool's sessions. Other accounts' sessions keep running the
old version until they are restarted.

## Managing plugins

**Manage Hosts → Edit host → Manage plugins** manages Herdr plugins on that
machine over the same authenticated connection.

- **Installed** shows versions, origins, activation, setup checks, and uninstall.
  Refresh checks the host again instead of remembering that a button was tapped.
- **Search** finds repositories tagged `herdr-plugin` on GitHub.
- **Install from a repository** accepts `owner/repo`, optionally followed by the
  folder that holds the plugin (`owner/repo/folder`, any number of folders
  down), and an optional ref.
  Private repositories reuse the host’s existing Git credentials when public
  metadata is unavailable; authentication prompts cannot be answered during
  automatic installation.

A listing is not an endorsement: installing a plugin runs its code on the host.
The catalogue tag alone does not prove that a repository contains a plugin.

### Where a repository keeps its plugin

A plugin is the folder that holds a `herdr-plugin.toml`. Most repositories keep
it at the top, but about one in sixteen of those in Herdr's marketplace keep it
in a folder, the most starred ones among them: the plugin of
`zenbu-labs/terminal-browser` is in `herdr-plugin/`, and Herdr installs it as
`zenbu-labs/terminal-browser/herdr-plugin`.

**Install** on a search result therefore finds the manifest first. It asks
GitHub for the manifest at the top of the repository, and only when there is
none for the repository's file listing, which it searches for the manifest by
name. Then:

- **One plugin:** it is installed from its folder.
- **Several plugins:** each is listed under the repository with its own
  **Install**, named by its folder. Nothing is chosen for you.
- **None:** the repository only wears the tag, and the sheet says so.

A repository with a manifest at the top is installed from the top; plugins it
keeps in folders as well are installed with **Install from a repository**.
If GitHub is rate limiting, or the listing is too large for GitHub to send
whole, the install is attempted from the top of the repository and the host
reports what it found.

### Plugins that draw pictures

AI Manager's terminal shows no pictures, and a program that draws them in a
Herdr pane sends megabytes a second to every attached client, which is enough
to freeze the session over a slow link. A plugin that draws pictures is
therefore not installed from the app, from the list or by typing its
repository: its row reads **Pictures not supported** and the sheet says what
told it so.

A plugin's manifest has no field for this, so the plugin's own words are read:
its manifest, the README beside it, and the README of its repository, for
"kitty graphics", "graphics protocol" or "sixel". Among the 120 most starred
plugins in Herdr's marketplace that finds five (terminal-browser,
terminal-code, herdr-browser, herdr-plannotator, herdr-pet), all of which draw
pictures, and no others. Files that cannot be read are no reason to refuse a
plugin. Installing one on the host with `herdr plugin install` is not
prevented; when such a program runs, the tab says **Pictures are not
supported** (see [architecture](architecture.md#no-pictures)).

### Updates

Opening **Manage plugins** asks the host what is newer, and the sheet says so on
every row, so a missing button is never the only sign that nothing is pending.

- **Plugins.** For each plugin installed from GitHub the host compares the
  installed commit with the upstream one. A plugin with nothing newer reads
  *Up to date*. One with an update shows **Update** and what it changes,
  `1.17.0 → 1.18.0`, read from the upstream manifest. Authors often change a
  plugin without touching its version number; the row then names the commits
  instead: `1.18.0 · 11de5a1 → d17a068`.
- **Herdr.** `herdr status` reports what is installed and running, not whether a
  newer release exists, so the host also reads Herdr's release list
  (`https://herdr.dev/latest.json`, the file `herdr update` itself uses). The
  row shows `0.9.4 → 0.9.5` with **Update Herdr**; `0.9.4 running → 0.9.5
  installed` with **Apply update** when a newer binary is waiting for the
  server; or *Up to date* with the button greyed out. When the list cannot be
  read or compared (no route to herdr.dev, or the preview channel, whose builds
  have no version number) the row says so and the button stays usable.

Plugin actions are blocked while the check runs.

### Dependency checks and activation

Before installing, MSAM resolves the requested revision to a commit, checks its
manifest and platform, and reads build metadata such as Cargo.toml, package.json,
and go.mod. Supported missing tools are installed before Herdr builds the plugin.
Rust uses rustup in the user's home directory. System dependencies use the host's
available package manager: apt, dnf, apk, pacman, Homebrew, or WinGet. Unix system
packages require root or working passwordless sudo; if access is unavailable,
installation stops with the package names needed. It never waits for a password
on an SSH exec channel. Unknown missing tools are reported rather than guessed.

The same checked commit is passed to Herdr. Success requires the expected plugin
ID, repository, resolved commit, and enabled state in the resulting inventory.
An unrelated plugin appearing, a zero exit code, or a stale previous installation
does not count as success. Disabled newly installed plugins are enabled and then
checked again.

### Setup action verification

Ferry's keybinding action reads the host's actual Herdr TOML configuration,
including HERDR_CONFIG_PATH and XDG_CONFIG_HOME overrides. Missing `prefix+m`
enables its installer; an existing binding to `shadowfax.ferry.open` displays
**Configured**. Conflicts are displayed without overwriting another command.
After invocation, the action log must report success and a fresh configuration
check must pass. The plugin executable is also checked for presence and execute
permission. These checks verify configuration and installation, not a simulated
interactive use of the plugin.

Other plugins can declare keybinding postconditions without an app-specific
button by adding this optional metadata to their manifest:

```toml
[metadata.msam.actions.install-keybindings]
keybindings = [{ key = "prefix+x", command = "example.plugin.open" }]
```

The action ID must match an existing non-contextual manifest action. A setup
action with no known verification contract remains visible as unverified and
cannot be invoked from the setup manager. File viewer transfer setup is checked
against its bindings, open command, and msam-send executable. Windows file viewer
transfer setup remains unavailable.

### Progress

Plugin work can take minutes. A modal names the step it is on and counts
elapsed time. There is deliberately **no percentage**: the host reports nothing
until it finishes, so any bar would be invented. The counter restarts when the step changes, covering dependency setup, plugin
installation, and verification separately.

## Function keys on iPad

Tap the **F1** button on the bar under the terminal to display F1–F12. Selecting a key sends
the same terminal escape sequence as a physical keyboard to the selected host
session. Herdr routes it to the currently focused tab or split. The button is
disabled when the selected session is disconnected.

## Opening a session

**+** in the tab strip → pick the host → optionally name a session.

An unnamed tab runs `herdr`; a named one runs `herdr --session <name>`. Both
mean "launch or attach", so reopening the app returns you to the same live
session. Two tabs on the same host with different names are independent.

If the selected tab loses its PTY or SSH connection while the app is active,
the three attempts wait 0 seconds, then 2 seconds, then 5 seconds respectively.
The third starts roughly 7 seconds after detection, plus time spent in the first
two failed attempts. AI Manager then stops; **Retry** starts a new three-attempt
budget. Unselected tabs remain lazy, and backgrounding the app cancels pending
automatic attempts.

When only the app's Herdr client PTY dies and the remote server survives,
recovery probes and reuses the authenticated SSH connection, then reattaches to
the original processes. An explicit Herdr server/session stop also leaves SSH
up, so recovery reuses that transport; its attach starts Herdr's snapshot
restoration because the pane processes were killed. A host reboot or SSH loss
instead fails the probe, disconnects the cached service, and redials SSH before
attaching. Snapshot restoration returns the layout, but not arbitrary shells,
servers, tests, or commands. Eligible supported-agent panes may resume their
native conversations only when the global restore setting remains enabled and
the other prerequisites above hold; other panes return as new shells in their
saved directories.
