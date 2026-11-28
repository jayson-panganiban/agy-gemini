# agy-gemini

Native macOS Swift bridge connecting **Antigravity** to **Google Gemini Desktop (`Gemini.app`)**—supporting both **Chat mode** and **Task mode** over a local menu-bar daemon and stdio MCP server.

> **Disclaimer:** `agy-gemini` is an independent, unofficial open-source project. It is not affiliated with, endorsed by, or sponsored by Google. Google, Gemini, and Antigravity are trademarks of their respective owners.

## Requirements

- macOS 13+
- Swift 5.10+ (Xcode or Command Line Tools)
- Google Gemini Desktop (`Gemini.app`) installed and signed in
- macOS Accessibility permission for `AgyGeminiDaemon.app`

## Quick Start

### 1. Build

```bash
./scripts/build-app.sh
```

This builds and signs:
- `build/AgyGeminiDaemon.app` — menu-bar daemon (status indicator + notifications when `Gemini.app` needs confirmation or finishes a task)
- `build/agy-gemini` — CLI and stdio MCP server

> **Tip (macOS Accessibility stability):** `build-app.sh` ad-hoc signs (`CODESIGN_IDENTITY=-`) by default, which can require removing and re-adding Accessibility permission after rebuilds. To keep Accessibility permission stable across rebuilds, create a self-signed Code Signing certificate in Keychain Access and run:
> ```bash
> CODESIGN_IDENTITY="Your Cert Name" ./scripts/build-app.sh
> ```

### 2. Install & Verify the Daemon

```bash
./build/agy-gemini service install
./build/agy-gemini doctor
```

Enable `build/AgyGeminiDaemon.app` in **System Settings → Privacy & Security → Accessibility**, make sure `Gemini.app` is running (and the macOS screen is unlocked), and restart if needed (`./build/agy-gemini service restart`). Re-run `./build/agy-gemini doctor` until `"ready": true`.

### 3. Register in Antigravity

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

Reload or restart Antigravity (or reconnect MCP servers) after editing `mcp_config.json` so the tools are picked up.

## Antigravity MCP Tools & Resources

- `gemini_status` — check daemon, Accessibility, screen lock, `Gemini.app`, and active/attention tasks
- `gemini_chats` — list `Gemini.app` sidebar conversations
- `gemini_folders` — list folders authorized in `Gemini.app`'s Folders menu
- `gemini_chat(chat, message, files?, create_if_missing?, wait?, timeout_seconds?, idempotency_key?)` — send a message in normal Chat mode (waits by default)
- `gemini_task(chat, prompt, workspace?, files?, create_if_missing?, wait?, timeout_seconds?, idempotency_key?)` — run a prompt in Task mode with an optional workspace folder or file attachments (non-blocking by default)
- `gemini_wait(task_id, wait_seconds?)` — inspect status/reply or wait with live MCP progress updates

**Resources:** `gemini://chat/{title}` (live transcript; `{title}` is URL-encoded) and `gemini://task/{task_id}` (persisted task JSON).

### Runtime Flows

- **Async Task & confirmations (`needs_attention`):** `gemini_task` returns a `taskId` immediately (unless `wait: true`), then `gemini_wait(task_id, wait_seconds)` blocks with live progress until `completed` or `needs_attention`. When `Gemini.app` displays a confirmation card, the daemon pauses in `needs_attention` and sends a macOS notification (clicking it focuses that chat)—approve in `Gemini.app`, then call `gemini_wait` again to capture the reply.
- **First-time workspace folder access (`folder_permission_required`):** If `workspace` is not yet authorized in `Gemini.app`'s Folders menu, `Gemini.app` prompts *"Allow Gemini to access files in `<folder>`?"* and the task fails with `folder_permission_required`. Click **Allow** in `Gemini.app` and retry.

## Examples

From Antigravity, ask naturally (e.g., *"Ask Gemini in Chat mode to review this mockup"* or *"Run a Gemini Task on this workspace to audit unused exports"*), or invoke the CLI directly:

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

## Optional: Expose `AGENTS.md` & Skills to `Gemini.app`

`agy-gemini context-mcp` is a standalone, stateless stdio MCP server you can add as a custom local MCP server in `Gemini.app`:

- **Command:** `/path/to/agy-gemini/build/agy-gemini`
- **Args:** `context-mcp`

It exposes `get_agents_md`, `list_skills`, and `read_skill` (plus matching MCP resources and prompts) from:
- `~/.gemini/AGENTS.md` (override with `GEMINI_AGENTS_PATH`)
- Skills roots (in precedence order): colon-separated `GEMINI_SKILLS_DIRS` → `GEMINI_SKILLS_CONFIG` / `~/.gemini/config/skills.json` → default fallback `~/.agents/skills` and `~/.gemini/skills`. Each path may point to a directory of skills or a single skill directory containing `SKILL.md`.

Example `~/.gemini/config/skills.json`:

```json
{
  "entries": [
    { "path": "~/.agents/skills" },
    { "path": "~/.gemini/skills" }
  ]
}
```

```bash
# Example: include specific plugin skills alongside global skills
GEMINI_SKILLS_DIRS="~/.agents/skills:~/.gemini/config/plugins/my-plugin/skills/my-skill" ./build/agy-gemini context-mcp
```

## Security & Trust Model

- **Local-only IPC:** State directories use `0o700` permissions; the Unix domain socket (`daemon.sock`), persisted task records, and LaunchAgent plist use `0o600` permissions (same-UID local access only).
- **Local file & folder attachment:** Any MCP client calling `gemini_chat` or `gemini_task` with `files` or `workspace` can attach local files or folders readable by your macOS user to `Gemini.app`. First-time workspace folders require clicking **Allow** in `Gemini.app`, and `agy-gemini` never auto-approves confirmation cards.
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

**State & logs:**
- State, socket & logs: `~/.local/share/agy-gemini` (`daemon.sock`, `tasks/`, `idem/`, `logs/daemon.stdout.log`, `logs/daemon.stderr.log`), overridable via `AGY_GEMINI_ROOT` or `--root <dir>`
- LaunchAgent plist: `~/Library/LaunchAgents/local.agy-gemini.daemon.plist`

**Accessibility stuck after rebuild:** In **System Settings → Privacy & Security → Accessibility**, remove (`-`) and re-add (`+`) `build/AgyGeminiDaemon.app`, then run `./build/agy-gemini service restart`.

## License

[MIT](LICENSE)
