// island-menubar.swift — IslandBar menu bar agent (monochrome rocket).
//
// Shows a 🚀 in the menu bar with a blinking dot when a terminal is waiting on
// a permission prompt, a live "Requesting now" list, recent history, a handled
// counter, a "Show requesting terminal" toggle, and "Start at login".
//
// State lives in ~/.island/config.json (atomic, flock-protected so the hook
// and this app never corrupt it). Built into IslandBar.app — see build-app.sh.

import AppKit

// `agentbar --mcp`: stdio MCP server agents launch to read the Studio.
if CommandLine.arguments.contains("--mcp") { StudioMCP.run() }
let app = NSApplication.shared
let delegate = MenuBarDelegate()
app.delegate = delegate
app.run()
