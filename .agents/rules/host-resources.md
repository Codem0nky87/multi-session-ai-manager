---
description: Host-side msam-* scripts (host service, collectors, updater, helpers) and their Python/shell/PowerShell tests
paths:
  - "app/MultiSessionAIManager/Resources/msam-*"
  - "tests/**"
  - "scripts/**"
trigger: glob
globs: "app/MultiSessionAIManager/Resources/msam-*, tests/**, scripts/**"
---
# Host-side resources

Sources: `docs/development.md` (Unified host service, CI), `docs/architecture.md` (Host-owned
agent updates), `docs/host-metrics.md`, `docs/host-setup.md`, `docs/security.md`.

## How they reach a host

- Everything in `Resources/msam-*` ships inside the IPA, and the upload lanes check that it is
  byte-identical to the source.
- The host service (`msam-host-agent.py`, installed by `msam-host-agent-install.py`) is staged as
  a complete checksummed bundle and validated before activation. Releases live under
  `~/.local/libexec/msam-host-agent/releases`. If a replacement fails its health check, the
  `current` release is restored. Service changes are refused while an agent update is active.
  Install, Start, Stop, Restart and Remove take the updater's lock and wait up to 10 s for it.
- On-demand helpers (`msam-host-software.py`, `msam-disk-usage.py`) go through
  `Core/HostHelperScript.swift`. Each is uploaded under its own content hash the first time a host
  needs that version, so it never touches the installed service.
- On macOS the installer compiles `msam-host-launcher.c.txt` with Apple's command-line tools, so
  the service shows up as `msam-host-agent`. It needs no pip packages or Python headers.

## Compatibility rules

- Hosts run Python 3.9 or newer. Third-party modules (`yaml`, `tomli`) are only optional, guarded
  imports. Don't add a hard dependency on a pip package.
- The metrics protocol is versioned (currently 2.3.0) and **additive**. Never remove or rename a
  key. New fields are optional in the Swift decoder, so an older collector still decodes, and
  `HostMetricsModelTests` covers both payload shapes. The historical `GB` field names carry GiB.
- Snapshot files (`status.json`, `metrics.json`): retry a refused replace or read (Windows),
  stamp the heartbeat before and after a reading (the service counts as running while the heartbeat
  is under 15 s old), and let a stream ride out 20 s of trouble before it ends and says why.
- The macOS service is a launchd `Background` job. Keep slow probes off the sampling path
  (`BackgroundProbe` in `msam-metrics.py`), and time a sample under `taskpolicy -b`, not in a login
  shell.
- Metrics readers use SSH exec streams, not a PTY, so terminal wrapping and escapes cannot corrupt
  JSON. Verify capabilities after an install instead of trusting an exit status.
- On Windows the service runs as SYSTEM in the agent account's profile. Setup refuses a
  non-administrator account. Quote values for PowerShell with `WindowsShell.quote`.

## Agent updates are fail-closed

- No target receives `/exit` until every requested executable has crossed the durable update
  boundary.
- Blocked, unknown or error states receive no input. Restores stop after three failed attempts.
  An ordinary shell pane can never become a target.
- The agent's state is read before every command typed into it, not only the first. A busy agent
  queues what is typed and runs it when its turn ends, so a target that is no longer idle waits
  (`working`, `attention_<state>`) without spending an attempt.
- A version that is unchanged or older after "success" counts as `failed_update`.
- Who owns a launcher is decided by where it leads (`resolve_path`), not by its folder. A copy
  shared by every account (an npm tree the account cannot write to) is never updated by the
  worker, and the vendor's installer is never run over a launcher that leads to one. The app's
  probe (`AgentToolVersionProbe`) applies the same rules; change both together.
- On macOS, quarantine is removed only under the verified-artifacts policy, after strict signature,
  publisher, `spctl` and inode checks. Never use UI scripting or a global Gatekeeper change.

## Tests

```sh
python3 -B -m unittest discover -s tests -v     # all Python suites (repo root)
bash scripts/test-msam-agent-updater.sh         # hermetic updater harness (fixtures/)
python3 scripts/test-ssh-file-transfer.py       # SSH exec file-transfer protocol, on Linux
```

Windows scripts can only be exercised by the Windows CI jobs. Push a `ci/<name>` branch (with the
owner's approval for the push), read the Windows jobs, then delete the branch. The
disposable-host diagnostics in `docs/development.md` are destructive and are allowed only on an
authorized disposable host.
