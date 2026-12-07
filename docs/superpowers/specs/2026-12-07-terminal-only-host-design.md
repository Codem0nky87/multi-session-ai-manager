# Terminal-Only Host Design

**Date:** 2026-12-07  
**Target:** `MultiSessionAIManager` (iOS / iPadOS 17.0+)  
**Status:** Built 2026-12-07, as designed. Two things differ from the text below: the PTY opener was renamed `openTabPTY`, and connecting also runs the connection's own read-only check of which system answered, so "exactly one command" in section 5 means that check and the shell. Not seen on a device when written; a Windows terminal-only host is unproven.

---

## 1. Context and problem

Every host in the app is a Herdr host. The add-host wizard cannot be finished
without one: step 2's "Next" needs Herdr 0.8.2 or newer, the metrics service
and the updater (`AddHostProvisioningModel.canContinue`), and the tab itself
starts `herdr`.

Some machines are wanted only for a shell and for port forwards: a server
where nothing may be installed, a jump box, an appliance. Today the only way
to reach one from the app is to install Herdr and the host service on it.
Declining in the wizard would not help either: a tab that connects to a host
with Python installs the host service on its own
(`MSAMMetricsInstaller.ensureInstalled`).

## 2. Goals and non-goals

### Goals

- A host can be saved from the wizard without Herdr.
- Its tab is the account's login shell, in the same terminal view: key bar,
  selection and copy, links, voice input, sending a file to the host.
- Port forwarding and the in-app browser through a forward work as on any host.
- Connecting to such a host installs nothing and writes nothing on it.
- Controls that need Herdr or the host service are hidden for that host.
- A terminal-only host can become a Herdr host later without being added again.

### Non-goals

- A shell that survives a disconnect. That is what Herdr is for.
- Metrics, attention, agents, plugins, spaces or browser spaces on such a host.
- A host service without Herdr.
- Noticing on its own that Herdr was installed on the host later.

## 3. How it works

### 3.1 The host's kind (`Core/Host.swift`)

`Host` gets `kind: HostKind` (`herdr` or `terminal`, a string in the saved
JSON). A saved host without the key decodes as `herdr`, so hosts that exist
today are unchanged. `Host.usesHerdr` is the one question the rest of the app
asks.

### 3.2 The wizard (`UI/Hosts/AddHostWizardView.swift`, `AddHostProvisioningModel.swift`)

- Step 2, in the Herdr card: once the SSH connection is up and Herdr is not
  ready (not installed, too old, or the check failed), a second button under
  "Install Herdr": **Use without Herdr**, with one line saying what that
  means (terminal and port forwarding only, nothing installed).
- It marks the draft `terminal` and goes straight to the summary. The host
  services card and the session-restore step are skipped.
- The summary shows "Terminal only" in place of the updater and app-approval
  rows. "Save Host" needs only a connected, idle wizard
  (`canSaveTerminalOnly`); the SSH login has been proven by then.
- "Back" from that summary returns to step 2 and clears the choice.
- After saving, the Herdr setup sheet that follows a new host is not opened.

Discovery stays read-only, as it is now.

### 3.3 The session (`Core/HerdrHostSession.swift`, `Core/HostConnection.swift`, new `Core/ShellLaunchCommand.swift`)

The existing session class serves both kinds and differs in three places:

| | Herdr host | Terminal-only host |
|---|---|---|
| Command in the PTY | `herdr` / `herdr --session <name>` | the login shell, in the host's working directory when one is set |
| Scrollback | Herdr's own (`.hostOwned`) | kept by the app (`.local`, 10 000 lines) |
| Started beside the tab | metrics stream (installs the host service), outbox watcher, attention watch, spaces polling | nothing |

- POSIX: `cd <quoted workdir> 2>/dev/null; exec "${SHELL:-/bin/sh}" -l`, the
  `cd` only when a working directory is set. Windows: `powershell.exe -NoLogo`,
  with `Set-Location` for the working directory.
- The missing-Herdr sentinel is not looked for, so `herdrMissing` cannot arise.
- Reconnecting is unchanged: after a drop, or after the shell ends, the tab
  reconnects under the existing attempt budget and starts a new shell. What
  the app already holds as scrollback stays.

### 3.4 What a terminal-only tab shows

Hidden, not greyed out. A greyed control explains nothing on a host that will
never have it; the explanation lives in one place, the host editor (3.5).

| Hidden | Kept |
|---|---|
| Metrics bar and provider pills (iPad top bar) | Port forwards pill and the in-app browser through a forward |
| Attention pill and "New Browser Space" (tab strip) | Key bar, including "Send a file to host" |
| Spaces heading, waiting count and spaces rows (iPhone bar and drawer) | Selection, copy, links, voice input |
| Session name when opening another tab on the host | Several tabs on the host, each its own shell |
| Host Service, AI Agents and Plugins (host editor); "Manage Host Service" and the updater warning (host list) | Port forwarding in the host editor |
| Herdr's "new" button interception, monitor space, session rollover | Apple Intelligence chat |

Apple Intelligence's Herdr actions (split, close and zoom a pane, new Herdr
tab) answer that the host has no Herdr.

### 3.5 Setting up Herdr later (`UI/Hosts/HostEditView.swift`)

For a terminal-only host the editor shows one section in place of the three
hidden ones: "Terminal only. Herdr is not set up on this host." and
**Set up Herdr**. That runs the wizard's steps 2 to 4 for the saved host; its
"Save Host" updates the host to `herdr`. Tabs open on that host are rebuilt,
so they start Herdr the next time they are shown.

## 4. Behaviour at the edges

- **Herdr appears on the host by other means:** the host stays terminal-only
  until "Set up Herdr" is used.
- **A Herdr host loses Herdr:** unchanged; the tab reports Herdr missing.
- **The shell ends or the link drops:** a new shell; whatever ran in the old
  one is gone.
- **A full-screen program (an editor, a pager):** it draws on the alternate
  screen as in any terminal, and there is no app scrollback while it runs.
- **Sending a file to the host:** uploads over SFTP when asked and creates the
  upload folder then. It is the only thing the app writes on such a host, and
  only on that action.
- **A forward through a hop:** needs an SSH client on the host, as today.

## 5. Testing

Hermetic unit tests:

- `Host`: a saved host without `kind` decodes as `herdr`; `terminal` survives
  a save and load.
- Wizard model: `canSaveTerminalOnly` needs a connected, idle wizard and no
  Herdr; discovery still installs nothing.
- `ShellLaunchCommand`: working directory quoted, no `cd` without one, the
  Windows form.
- Session, over the fake transport: a terminal-only tab opens exactly one PTY
  with the shell command and sends no other command to the host (no metrics
  install, no outbox watcher, no attention connection); output containing the
  missing-Herdr sentinel does not change its status.
- Gating: each hidden control asks `usesHerdr`; a table test over the list in
  3.4 where the rule is a function.

On a device, by the owner: the wizard path, scrolling and gestures in a plain
shell, a port forward and the in-app browser, and the hidden controls on iPad
and iPhone. A Windows terminal-only host is built to the same rule and not
proven without one.

## 6. Risks

- Code not yet found that assumes Herdr's frame: where a tapped link is
  looked for, how the grid is sized, gestures that send wheel notches.
- The session class gains a second mode. The three differences in 3.3 are the
  whole of it; anything further is a sign the design is being outgrown.
