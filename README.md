<div align="center">
  <img src="assets/logo-black.png#gh-light-mode-only" height="84" alt="Agentbar">
  <img src="assets/logo-white.png#gh-dark-mode-only" height="84" alt="Agentbar">
  <h1>Agentbar</h1>
  <p><b>Stop babysitting the terminal.</b></p>
  <p>Catch your AI coding agent's permission prompts in a Dynamic Island at the notch.<br>Approve or deny at a glance, then get back to work.</p>
  <p><a href="docs/install.md">Install</a> · macOS 13+ · Apple silicon · MIT</p>
</div>

<p align="center">
  <img src="assets/og.png" width="660" alt="Agentbar Dynamic Island permission prompt at the notch">
</p>

---

## What it is

**The new-age IDE for your default Terminal.** You don't need another editor. `Agentbar` turns the Terminal you already live in into an agent-native workspace, so the place your agents run is finally the place you run them from.

It starts with permission control: when Claude Code wants to run a command, edit a file, or hit the network, it asks for permission. `Agentbar` intercepts that ask with a **PermissionRequest hook**, drops it into a **Dynamic Island at your MacBook notch**, raises the exact terminal window that's asking, and lets you **Approve / Disapprove** in one click. Decide, and the window tucks itself away. You never break flow or babysit a terminal again.

From there it layers on the rest of an agent workflow: **workspaces** to jump between projects, one-click **Run Project** with clickable dev URLs, live **per-project token usage** in the menu bar and as terminal spinner tips, **Review Changes** before they land, and an **audit log**, all on top of Terminal, iTerm, Cursor, and VS Code. Free and open source under MIT; everything stays on your Mac.

## How it works

```
agent asks → hook fires → the notch expands → you nod → decision returns to the agent
```

1. **Your agent knocks**: the `PermissionRequest` hook intercepts before the CLI prompt.
2. **Agentbar opens the door**: the Dynamic Island shows the terminal · project · tty and the command; that window comes forward.
3. **You nod, it runs**: Approve → `{"behavior":"allow"}`, Disapprove → `{"behavior":"deny"}`, ignore → it times out and defers to the normal CLI prompt. The window minimizes.

## Features

- **Dynamic Island at the notch**: a smooth reveal with support for Reduce Motion.
- **Knows who's asking**: every prompt is tagged `app · project · ttys004` and raises that exact window (Terminal & iTerm by tty; Cursor & VS Code by app).
- **Menu bar agent**: an 👽 alien mark with a blinking dot when a terminal is waiting, a live "Requesting now" list across sessions, recent history, and a handled counter.
- **Policy-aware approvals**: central/user JSON rules can auto-allow safe commands, deny dangerous commands, require human review, or delegate high-risk decisions.
- **Risk detection + audit history**: destructive commands, privilege escalation, package installs, publishing, remote scripts, network/cloud access, writes, and possible secret exposure are tagged locally.
- **Auto window control**: raises the requesting window (toggleable), minimizes it after you decide.
- **Local permission path**: the hook and island UI run entirely on your Mac. State lives in `~/.island/` (atomic, flock-protected). No accounts, no telemetry on the permission path.
- **Optional menu bar extras**: GitHub heatmap, arXiv research tips, X follower count, and favicon bookmarks may call external APIs when you configure them. These are opt-in and separate from permission decisions.

## Agent monitoring

- **Hook Health** checks the default Claude and Codex permission registrations, executable scripts and Codex trust. A receipt records when a panel becomes visible. If a request starts without a receipt, Agentbar reports it after eight seconds. A CLI that never sends an event cannot supply a receipt.
- **Agent Activity** reads local session logs for Claude Code and Codex. It shows active projects, announces completed turns and waiting states, and opens a specific previous session in Terminal. A completed turn does not guarantee a successful task.
- **Daily Limits** tracks tokens and user-priced estimates, warns at 80% and 100%, and optionally blocks new prompts. See [setup and limitations](docs/install.md#activity-and-daily-limits).

## Install

```sh
git clone https://github.com/karthiknagpuri/sudoor.git agentbar
cd agentbar
./Scripts/install.sh
```

Then add the hook to `~/.claude/settings.json` and restart Claude Code. See [docs/install.md](docs/install.md).

## Build

Building needs Xcode 26 or newer (Swift 6.2).

```sh
swift build -c release      # compiles IslandPrompt + Agentbar
./Scripts/build.sh          # assembles ~/Applications/Agentbar.app (ad-hoc signed)
```

## Layout

```
Sources/AgentbarCore/   shared helpers (decision gate, safe run tokens)
Sources/IslandPrompt/   the notch popup (SwiftUI/AppKit, returns the decision on stdout)
Sources/Agentbar/       the menu bar agent (AppKit + SMAppService login item)
hooks/                  claude-permission-hook.sh + sudoor-codex-hook.sh adapters
Scripts/                build.sh, install.sh, audit-export.sh
assets/                 logo, menu-bar icon, OG image
site/                   the sudoor.bar landing page
docs/                   architecture + install guides
```

## Enterprise controls

Agentbar supports a local-first control plane:

- centralized policy at `/Library/Application Support/sudoor/policy.json`
- user/team policy at `~/.island/policy.json` and `~/.island/policies/*.json`
- per-project rules
- auto allow/deny/ask/delegate effects
- risky command classification
- normalized adapter input for Claude Code plus future Codex/Cursor/Goose/Cline wrappers
- local JSONL/CSV audit export via `Scripts/audit-export.sh`

See [docs/architecture.md](docs/architecture.md) and [docs/policy.example.json](docs/policy.example.json).

## License

MIT © Karthik Nagapuri
