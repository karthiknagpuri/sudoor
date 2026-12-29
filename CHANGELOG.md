# Changelog

## Unreleased

sudoor is now **Agentbar**. The bundle id, `~/.island` folder and hook file names are unchanged, so existing installs keep working.

- Fixed: Approve and Deny did nothing on Macs without `flock`, which is every stock Mac.
- Studio window (⌥⌘J): terminals, editor, live preview, canvas and notes for each project.
- Agent Activity, Hook Health and Daily Limits in the menu bar.
- Terminal tabs (⌥⌘T), companion browser (⌥⌘B), local servers, network speed and water reminders.
- Subscription tracker with renewal reminders.
- Stricter policies: allow rules reject shell metacharacters and high-risk commands.
- Much lower CPU and memory use when reading Claude Code usage.

## 1.0 — 2026-06-16

First release.

- Dynamic Island permission prompt at the MacBook notch (genie-in / genie-out).
- `PermissionRequest` hook for Claude Code — Approve / Disapprove / defer-to-CLI.
- Source tagging: `app · project · tty`; raises the exact requesting window.
- Per-window raise + minimize for Terminal & iTerm (Automation) and Cursor & VS Code (Accessibility).
- Menu bar agent: alien mark, blinking dot when waiting, live "Requesting now" list, recent history, handled counter.
- `SMAppService` login item; atomic flock-protected state in `~/.island/config.json`.
- Landing page at sudoor.bar.
