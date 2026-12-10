# Orca Agent Notch

A lightweight, native macOS companion that brings your **Orca** and local AI coding agents (**AGY / Antigravity, Grok, Codex, Claude Code**) to life on your MacBook notch, screen edges, or a draggable floating pill.

> Built on top of the open-source [`realfishsam/agent-notch`](https://github.com/realfishsam/agent-notch) (MIT License), customized with native Orca SQLite monitoring, Peeko-inspired soft-gradient buddies, multi-placement support, and smart notifications.

## Features

- **Full Ecosystem Coverage**
  - **Orca**: Real-time read-only monitoring of `~/Library/Application Support/orca/agent-session-domain.db` for **AGY (Antigravity)**, **Grok**, **Codex**, and **Claude Code** with exact turn-level busy/idle detection (zero 30s afterglow).
  - **Standalone Antigravity**: Desktop (`~/.gemini/antigravity`), IDE (`antigravity-ide`), and CLI (`antigravity-cli`).
  - **Standalone Codex & Claude Code**: Codex Desktop / CLI (`~/.codex/sessions`) and Claude Code CLI (`~/.claude/projects`).
- **Per-Session Squad & Soft-Gradient Art**
  - Each active session gets its own distinct silhouette (cloud, star, squircle, clover, arch, droplet) and luminous gradient palette.
  - Clear visual separation between **Needs Decision (`?` amber glow)**, **Working (color + breathing glow + mini terminal card)**, **Just Finished (`^ ^` happy eyes + green check)**, and **Stopped (dimmed, resting)**.
- **4 Placement Modes** (switchable from the native white menu bar icon)
  - **Left Edge / Right Edge (Peek Mode)**: Buddies cling directly to the screen edge peeking 2/3 out, smoothly sliding out to full body on hover.
  - **Notch Wings**: Seamless black wing extension beside the MacBook notch.
  - **Floating Pill**: Freely draggable anywhere on screen with automatic position persistence.
- **Smart Notifications & 30-Min Auto-Hide**
  - Lightweight click-to-focus toast bubbles and optional gentle macOS sounds (`Glass` / `Tink`) when an agent needs your decision or finishes a turn while you're in another app.
  - Automatically hides after 30 minutes of inactivity and wakes up the moment any agent starts working.

## Build & Run

Requires macOS 12+ and Swift Command Line Tools (no full Xcode required):

```sh
swiftc -O main.swift -lsqlite3 -o OrcaAgentNotch
./OrcaAgentNotch &
```

Debug a single scan cycle:

```sh
./OrcaAgentNotch --scan
```

## License

MIT License — see [LICENSE](LICENSE). Originally forked from [realfishsam/agent-notch](https://github.com/realfishsam/agent-notch).
