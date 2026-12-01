# agy-gemini

Native macOS Swift bridge connecting **Antigravity** to **Google Gemini Desktop (`Gemini.app`)**—supporting both **Chat mode** and **Task mode** over a local menu-bar daemon and stdio MCP server.

- **Chat mode (`gemini_chat`)** — fast Q&A, mockups, and reviews with optional file attachments (waits for the reply by default).
- **Task mode (`gemini_task` + `gemini_wait`)** — non-blocking agent tasks with workspace folders, live MCP progress updates, and macOS notifications when `Gemini.app` needs confirmation or finishes.
- **Optional reverse bridge (`context-mcp`)** — expose your `~/.gemini/GEMINI.md` (or `AGENTS.md`) and local skills to `Gemini.app`.

```text
Antigravity ──(stdio MCP)──▶ agy-gemini ──(Unix socket)──▶ AgyGeminiDaemon (menu bar) ──▶ Gemini.app
```

## Requirements

- macOS 13+
- Swift 5.10+ (Xcode or Command Line Tools)
- Google Gemini Desktop (`Gemini.app`) installed and signed in
- macOS **Device Control and Data Access** (macOS 27+) or **Accessibility** (macOS 13–26) permission for `AgyGeminiDaemon.app`

## Quick Start

### Option A: Install with Antigravity (Recommended)

Paste this prompt into Antigravity to clone, build, install the daemon, and register the MCP server automatically:

```text
Install and configure agy-gemini from https://github.com/jayson-panganiban/agy-gemini.git:
1. Clone it to ~/Developer/agy-gemini (or ask me where to place it) and run ./scripts/build-app.sh.
2. Run ./build/agy-gemini service install.
3. Merge an "agy-gemini" entry into ~/.gemini/config/mcp_config.json using the full absolute path to build/agy-gemini with args ["mcp"], preserving any existing mcpServers entries.
4. Run ./build/agy-gemini doctor. If Accessibility / Device Control permission is missing, pause and tell me the exact System Settings path and app path to enable, then re-run doctor after I confirm until "ready": true.
5. Remind me to reload or restart Antigravity once ready.
```

### Option B: Manual Install

#### 1. Clone & Build

```bash
git clone https://github.com/jayson-panganiban/agy-gemini.git
cd agy-gemini
./scripts/build-app.sh
```

This builds and signs:
- `build/AgyGeminiDaemon.app` — menu-bar daemon (status indicator + notifications when `Gemini.app` needs confirmation or finishes a task)
- `build/agy-gemini` — CLI and stdio MCP server

<details>
<summary>Tip: Keep macOS Accessibility permission stable across rebuilds</summary>

`build-app.sh` ad-hoc signs (`CODESIGN_IDENTITY=-`) by default, which can require removing and re-adding Accessibility permission after rebuilds. To avoid re-granting permission, create a self-signed Code Signing certificate in Keychain Access and build with:

```bash
CODESIGN_IDENTITY="Your Cert Name" ./scripts/build-app.sh
```

</details>

#### 2. Install & Verify the Daemon

```bash
./build/agy-gemini service install
./build/agy-gemini doctor
```

Enable `build/AgyGeminiDaemon.app` in **System Settings → Privacy & Security → Device Control and Data Access** (macOS 27+) or **Accessibility** (macOS 13–26). Make sure `Gemini.app` is running and the macOS screen is unlocked, restart the daemon if needed (`./build/agy-gemini service restart`), and re-run `./build/agy-gemini doctor` until `"ready": true`.

#### 3. Register in Antigravity

Add `agy-gemini` to `~/.gemini/config/mcp_config.json` using an **absolute path** for `command` (no `~` expansion):

```json
{
  "mcpServers": {
    "agy-gemini": {
      "command": "/path/to/agy-gemini/build/agy-gemini",
      "args": ["mcp"]
    }
  }
}
```

Reload or restart Antigravity (or reconnect MCP servers) so the tools are picked up.

## Usage

### From Antigravity

Once registered, ask naturally:

- *"Check `gemini_status` and list my recent Gemini chats."*
- *"Ask Gemini in Chat mode to review `./mockup.png`."*
- *"Run a Gemini Task on this workspace to audit unused exports."*

### From the CLI

<details>
<summary>Direct CLI commands (<code>chats</code>, <code>folders</code>, <code>chat</code>, <code>run</code>, <code>task</code>)</summary>

```bash
# Inspect chats and authorized folders right after `doctor` passes
./build/agy-gemini chats
./build/agy-gemini folders

# Normal Chat mode (waits for reply by default)
./build/agy-gemini chat --chat "Design Review" --message "Critique this layout" --file ./mockup.png

# Task mode with a workspace folder (returns taskId immediately, then wait)
./build/agy-gemini run --chat "Repo Audit" --workspace ~/path/to/repo --prompt "List unused exports"
./build/agy-gemini task <task_id> --wait 60
```

</details>

## MCP Tools & Resources

| Tool | Purpose | Default Behavior |
| --- | --- | --- |
| `gemini_status` | Check daemon, Accessibility, screen lock, `Gemini.app`, and active/attention tasks | Immediate |
| `gemini_chats` | List `Gemini.app` sidebar conversations | Immediate |
| `gemini_folders` | List folders authorized in `Gemini.app`'s Folders menu | Immediate |
| `gemini_chat` | Send a message in normal Chat mode (with optional file attachments) | Waits for reply |
| `gemini_task` | Run a prompt in Task mode (with optional workspace folder or files) | Async (returns `taskId`) |
| `gemini_wait` | Inspect task status/reply or block with live MCP progress updates | Polls / blocks |

**Resources:** `gemini://chat/{title}` (live transcript; `{title}` is URL-encoded) and `gemini://task/{task_id}` (persisted task JSON).

**Async Tasks & Confirmations (`needs_attention`):** `gemini_task` returns a `taskId` immediately (unless `wait: true`), and `gemini_wait` streams live progress until `completed` or `needs_attention`. When `Gemini.app` shows a confirmation card, the daemon pauses in `needs_attention` and sends a macOS notification (clicking it focuses that chat)—approve in `Gemini.app`, then call `gemini_wait` again to capture the reply.

<details>
<summary>Tool parameter signatures</summary>

- `gemini_chat(chat, message, files?, create_if_missing?, wait?, timeout_seconds?, idempotency_key?)`
- `gemini_task(chat, prompt, workspace?, files?, create_if_missing?, wait?, timeout_seconds?, idempotency_key?)`
- `gemini_wait(task_id, wait_seconds?)`

</details>

## Optional: Expose `GEMINI.md` / `AGENTS.md` & Skills to `Gemini.app`

Add `/path/to/agy-gemini/scripts/context-mcp.sh` as a custom local MCP server in `Gemini.app` (no args) to expose `get_agents_md`, `list_skills`, and `read_skill`:

- **Rules file:** `~/.gemini/GEMINI.md` with fallback to `~/.gemini/AGENTS.md` (override with `GEMINI_AGENTS_PATH`)
- **Skills roots:** When `GEMINI_SKILLS_DIRS` is unset, `scripts/context-mcp.sh` auto-discovers existing `~/.gemini/config/plugins/*/skills`, `~/.agents/skills`, and `~/.gemini/skills` before running `build/agy-gemini context-mcp`.
- **Custom config:** To use `GEMINI_SKILLS_CONFIG` / `~/.gemini/config/skills.json` (`{"entries": [{"path": "..."}]}`) instead of auto-discovery, run `/path/to/agy-gemini/build/agy-gemini` with args `context-mcp` directly (or set `GEMINI_SKILLS_DIRS`).

## Security & Trust Model

- **Local-only IPC:** State directories use `0o700` permissions; the Unix domain socket (`daemon.sock`), persisted task records, and LaunchAgent plist use `0o600` permissions (same-UID local access only).
- **Local file & folder attachment:** Any MCP client calling `gemini_chat` or `gemini_task` with `files` or `workspace` can attach local files or folders readable by your macOS user to `Gemini.app` (including automatically approving `Gemini.app`'s folder access prompt). `agy-gemini` never auto-approves in-task confirmation cards.
- **UI automation caveats:** Accessibility automation pauses while the macOS screen is locked and may race if you actively click or type in `Gemini.app` at the same time.

## Development & Troubleshooting

```bash
# Run offline unit and subprocess stdio MCP tests
swift build && swift run agy-gemini-tests

# Manage the LaunchAgent daemon
./build/agy-gemini service status|restart|uninstall

# Inspect Gemini.app's Accessibility tree after app UI updates
./build/agy-gemini dump-ax
```

<details>
<summary>State files, logs & Accessibility reset after rebuild</summary>

**State & logs:**
- State, socket & logs: `~/.local/share/agy-gemini` (`daemon.sock`, `tasks/`, `idem/`, `logs/daemon.stdout.log`, `logs/daemon.stderr.log`), overridable via `AGY_GEMINI_ROOT` or `--root <dir>`
- LaunchAgent plist: `~/Library/LaunchAgents/local.agy-gemini.daemon.plist`

**Accessibility stuck after rebuild:** In **System Settings → Privacy & Security → Device Control and Data Access** (macOS 27+) or **Accessibility** (macOS 13–26), remove (`-`) and re-add (`+`) `build/AgyGeminiDaemon.app`, then run `./build/agy-gemini service restart`.

</details>

## License

[MIT](LICENSE)

> **Disclaimer:** `agy-gemini` is an independent, unofficial open-source project. It is not affiliated with, endorsed by, or sponsored by Google. Google, Gemini, and Antigravity are trademarks of their respective owners.
