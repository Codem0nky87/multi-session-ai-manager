---
description: Load-bearing terminal rendering, gesture and geometry rules, and how to verify a rendering fix
paths:
  - "app/MultiSessionAIManager/UI/Terminal/**"
  - "app/MultiSessionAIManager/Core/Terminal*.swift"
  - "app/MultiSessionAIManager/Core/PTYResizeSender.swift"
  - "app/MultiSessionAIManager/Core/HerdrLaunchCommand.swift"
trigger: glob
globs: "app/MultiSessionAIManager/UI/Terminal/**, app/MultiSessionAIManager/Core/Terminal*.swift, app/MultiSessionAIManager/Core/PTYResizeSender.swift, app/MultiSessionAIManager/Core/HerdrLaunchCommand.swift"
---
# Terminal

Sources: `docs/architecture.md` (Terminal rendering, The remote command), `docs/terminal.md`
(Geometry), `docs/development.md` (Live UI tests).

`TerminalEmulator` drives a **headless** SwiftTerm core and renders it to SwiftUI each frame. It
does not embed SwiftTerm's iOS `TerminalView`, so the app keeps control of the grid, selection and
gestures.

## Gesture rules (easy to break)

- The key-input overlay must **not** hit-test, or scrolling dies.
- Taps must be `simultaneousGesture`, or pane focus fights the scroll view.
- Auto-scroll is gated on a bottom anchor, not on output arriving.
- Pane-divider drags need a UIKit `UIPanGestureRecognizer`. A SwiftUI `DragGesture` over a
  `UIScrollView` does not fire reliably.

## Geometry

- Derive the grid from the scroll view's **own bounds**, not the frame it was allotted, and hold
  one row back. A stale, high viewport sample makes Herdr draw rows that do not fit.
- The alternate screen pins to the top and never follows the tail. Otherwise the first rows, where
  Herdr draws its tab bar, get hidden.
- With the key bar collapsed, keep a strip at the bottom free for the iPadOS window-resize grip.
- `PTYResizeSender` delivers sizes one at a time, in order, ending on the newest. A session
  re-sends the grid if it changed while its PTY was still opening.
- Herdr lays a session out for the client that last claimed it. The app reports focus (xterm mode
  1004) when a terminal leaves or regains view, and on a tap at most once a second.

## Remote command and output

- `HerdrLaunchCommand` runs `$SHELL -lc '…; exec herdr --session <name>'`. The login shell finds
  Herdr, and `exec` leaves no process between the PTY and the TUI.
- The missing-Herdr sentinel is printed as split arguments, so the literal never appears in the
  echoed command. The scan is bounded to a fresh channel's first 4 KB.
- `TerminalPictureFilter` strips kitty graphics commands before the core sees them. The terminal
  shows text only, and the plugin manager does not install plugins that draw pictures.

## Verifying a change

- To verify a rendering fix, drive a real TUI in the app and compare the screen with
  `tmux capture-pane` from the same session. A screenshot does not prove the emulator agrees with
  the host, and testing the shell after pressing Esc tests the wrong thing.
- For keyboard and key-bar overlap, run
  `PhoneLayoutLiveUITests/test5KeyboardMeetsQuickKeysAcrossRotation` on both an iPad and an iPhone
  simulator. Unit tests cannot detect SwiftUI applying a second inset.
