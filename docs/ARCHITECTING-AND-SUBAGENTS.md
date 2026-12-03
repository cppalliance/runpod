All these steps are now possible via the script at [docs/scripts/claude-code-setup.sh](scripts/claude-code-setup.sh). Just run the script.

## Using the pod alongside the Claude models

The [wrapper script](AGENTS.md#wrapper-script) points Claude Code at the pod for
everything, so a wrapper session has only `deepseek-v4-pro` available. This page
sets up a small local router instead: requests naming a pod model go to the pod,
everything else goes to `api.anthropic.com` under your own Claude subscription or
API key. Both are then selectable from `/model` in the same session.

Use the wrapper script instead if you want an all-DeepSeek session with nothing
extra to run.

To be provided by an admin:
POD_URL=
API_KEY=

### 1. Get the router

You need Node.js 18+ (`node --version`) and Claude Code 2.1.196 or newer
(`claude --version`).

The router is a single file with no dependencies. Put it anywhere you keep
long-lived tools; this page uses `~/.local/share/claude-router`.

```bash
mkdir -p ~/.local/share/claude-router
curl -fsSL -o ~/.local/share/claude-router/router.mjs \
  https://raw.githubusercontent.com/cppalliance/runpod/master/docs/claude-router/router.mjs
```

### 2. Configure it

Save this as `~/.local/share/claude-router/config.json`, filling in `$POD_URL`
and `$API_KEY`:

```json
{
  "podUrl": "https://YOUR-POD-8000.proxy.runpod.net",
  "podApiKey": "YOUR_POD_API_KEY",
  "podModels": ["deepseek-v4-pro"],
  "anthropicUrl": "https://api.anthropic.com",
  "host": "127.0.0.1",
  "port": 8787,
  "timeoutMs": 660000
}
```

It holds your pod key, so keep it out of any repository:

```bash
chmod 600 ~/.local/share/claude-router/config.json
```

`podModels` lists the models that go to the pod; a trailing `*` is a prefix
match, e.g. `"deepseek*"`.

### 3. Start it

```bash
node ~/.local/share/claude-router/router.mjs
```

```
claude-router listening on http://127.0.0.1:8787
  pod       https://YOUR-POD-8000.proxy.runpod.net  models: deepseek-v4-pro
  anthropic https://api.anthropic.com (client credentials forwarded untouched)
```

Check it from another terminal before going further — a bad pod URL or key looks
like a broken CLI once Claude Code is pointed here:

```bash
curl -s localhost:8787/_router/health | jq '{ok, pod}'
```

```json
{
  "ok": true,
  "pod": "ok"
}
```

### 4. Point Claude Code at it

Add an `env` block to `~/.claude/settings.json` (or a project's
`.claude/settings.json` to scope it to one repository):

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://127.0.0.1:8787",
    "CLAUDE_CODE_AUTO_MODE_SERVER": "0",
    "ANTHROPIC_CUSTOM_MODEL_OPTION": "deepseek-v4-pro",
    "ANTHROPIC_CUSTOM_MODEL_OPTION_NAME": "DeepSeek V4 Pro (pod)",
    "ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION": "Self-hosted DeepSeek V4 Pro"
  }
}
```

Do not set `ANTHROPIC_AUTH_TOKEN` or `ANTHROPIC_API_KEY` here: they override your
Claude subscription for every model and disable claude.ai connectors. The router
sends the pod key itself. Likewise leave `ANTHROPIC_DEFAULT_OPUS_MODEL` and its
siblings unset — those are what pin the Claude aliases to DeepSeek in the wrapper
script.

`CLAUDE_CODE_AUTO_MODE_SERVER` keeps auto mode working on the pod. Auto mode's
safety check normally runs on Anthropic's servers, inside each model request;
requests to the pod never reach Anthropic, so nothing checks them, and Claude
Code shows "Auto mode can't check actions in this session" and asks before
every edit and shell command. (Claude Code 2.1.335 still falls back to its own
check in most sessions, but its changelog says an upcoming release removes
that.) `"0"` makes Claude Code always run its own check: one request to Claude
Sonnet 5 per checked action, which the router sends to Anthropic on your
subscription. Those count toward your usage, on Claude models too, where the
server's check would otherwise be free. `/status` shows **Auto mode server:
Disabled** when it is in effect.

Once OpenRouter is set up, [openrouter.ai.md](openrouter.ai.md) step 3 adds
`"CLAUDE_CODE_AUTO_MODE_MODEL": "anthropic/claude-haiku-5-5"`, which moves those
checks to Claude Haiku on OpenRouter. Then they no longer depend on your Claude
allowance: when it runs out, auto mode keeps working on the pod and the
OpenRouter models. (With checks on Anthropic, every edit and command would be
refused as "rate-limited" until the allowance resets.) Haiku is a Claude model
judging the actions, on a small model that no one uses for their main work — and
at $0.10 per million input tokens, a check on a long transcript costs a fraction
of a cent. Note that the checks are OpenRouter spend, and they run in Claude
sessions too.

### 5. Check it works

Restart Claude Code. `/model` now lists **DeepSeek V4 Pro (pod)** underneath the
built-in models, and selecting it prints a warning that the model is unrecognized
and a 200k context window is assumed. That is expected.

```bash
claude -p "Reply with exactly: pod-ok" --model deepseek-v4-pro
claude -p "Reply with exactly: anthropic-ok" --model sonnet
```

The router prints one line per request, so you can see where each went:

```
deepseek-v4-pro -> pod 200 2067ms
claude-sonnet-5 -> anthropic 200 1438ms
```

### 6. Keep it running

#### Linux (systemd)

`~/.config/systemd/user/claude-router.service`:

```ini
[Unit]
Description=claude-router
After=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/node %h/.local/share/claude-router/router.mjs
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
```

Use the path from `command -v node` if yours is not `/usr/bin/node`.

```bash
systemctl --user daemon-reload
systemctl --user enable --now claude-router
journalctl --user -u claude-router -f
```

Add `loginctl enable-linger $USER` if you work over SSH and want the router
running when you are not logged in.

To restart it after changing `config.json` or `router.mjs`:
`systemctl --user restart claude-router`.

To undo all of this: `systemctl --user disable --now claude-router`, then remove
the `env` block from `~/.claude/settings.json`.

#### macOS (launchd)

macOS runs background services with launchd. A per-user service is a
*LaunchAgent*: a property list in `~/Library/LaunchAgents` that starts when you
log in and is restarted if it exits — the counterpart of the systemd user unit
above.

launchd does not expand `~` or `$HOME`, so every path in the file must be
absolute. This writes
`~/Library/LaunchAgents/org.cppalliance.claude-router.plist` with your home
directory and your `node` filled in (`/opt/homebrew/bin/node` on Apple Silicon
Homebrew, `/usr/local/bin/node` on Intel):

```bash
mkdir -p ~/Library/LaunchAgents ~/Library/Logs
cat > ~/Library/LaunchAgents/org.cppalliance.claude-router.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>org.cppalliance.claude-router</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(command -v node)</string>
    <string>$HOME/.local/share/claude-router/router.mjs</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>2</integer>
  <key>StandardOutPath</key>
  <string>$HOME/Library/Logs/claude-router.log</string>
  <key>StandardErrorPath</key>
  <string>$HOME/Library/Logs/claude-router.log</string>
</dict>
</plist>
EOF
plutil -lint ~/Library/LaunchAgents/org.cppalliance.claude-router.plist
```

Load and start it, then watch the log:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/org.cppalliance.claude-router.plist
launchctl print gui/$(id -u)/org.cppalliance.claude-router | grep -E 'state|pid'
tail -f ~/Library/Logs/claude-router.log
```

It starts again by itself at every login. To restart it after changing
`config.json` or `router.mjs`:

```bash
launchctl kickstart -k gui/$(id -u)/org.cppalliance.claude-router
```

To undo all of this:

```bash
launchctl bootout gui/$(id -u)/org.cppalliance.claude-router
rm ~/Library/LaunchAgents/org.cppalliance.claude-router.plist
```

then remove the `env` block from `~/.claude/settings.json`.

**Running without anyone logged in.** A LaunchAgent stops when you log out —
the same limit `loginctl enable-linger` lifts on Linux. If the router must run
regardless, make it a *LaunchDaemon* instead: add a `UserName` key with your
short user name (so it runs as you, not root, and still reads your
`config.json`), put the file in `/Library/LaunchDaemons`, owned by root, and
load it into the system domain:

```bash
sudo cp ~/Library/LaunchAgents/org.cppalliance.claude-router.plist /Library/LaunchDaemons/
sudo plutil -insert UserName -string "$(id -un)" /Library/LaunchDaemons/org.cppalliance.claude-router.plist
sudo chown root:wheel /Library/LaunchDaemons/org.cppalliance.claude-router.plist
sudo chmod 644 /Library/LaunchDaemons/org.cppalliance.claude-router.plist
launchctl bootout gui/$(id -u)/org.cppalliance.claude-router 2>/dev/null
rm ~/Library/LaunchAgents/org.cppalliance.claude-router.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/org.cppalliance.claude-router.plist
```

For a daemon, use `system/` in place of `gui/$(id -u)/` in the `kickstart`,
`print` and `bootout` commands above, with `sudo`.

### Web search

Built-in `WebSearch` is served by Anthropic's API, so it works on the Claude
models and fails while DeepSeek is selected. Install the Brave MCP server as
described in [AGENTS.md](AGENTS.md#web-search-brave-mcp); it works on both.

Do not add the global `WebSearch` deny rule from [INFO.md](INFO.md) here — with
the router, WebSearch is still useful on the Claude models.

### Running more work on the pod

The setting above only adds DeepSeek to the picker. These, in the same `env`
block, move work onto the pod without being asked:

| Variable | Effect |
| --- | --- |
| `ANTHROPIC_DEFAULT_HAIKU_MODEL` | Background work — session titles, summaries, small classification calls |
| `CLAUDE_CODE_SUBAGENT_MODEL` | Subagents (see below) |
| `ANTHROPIC_MODEL` | Makes DeepSeek the default model for the session |

Set all three to `deepseek-v4-pro` and only your own `/model` choice still runs
on Claude.

### Subagents

Subagents are usually where the tokens go, so this is the setting worth changing:

```json
{
  "env": {
    "CLAUDE_CODE_SUBAGENT_MODEL": "deepseek-v4-pro"
  }
}
```

A subagent's own `model:` frontmatter wins over this variable, and a model passed
for a single invocation wins over both. (In Claude Code older than 2.1.251 the
variable came first instead.)

The built-in `Explore` and `Plan` agents ignore the variable. Explore fan-outs are
high-volume, low-judgment work and worth moving deliberately — a user-level agent
of the same name replaces the built-in:

`~/.claude/agents/Explore.md`:

```markdown
---
name: Explore
description: Read-only search agent for broad fan-out searches across the codebase.
model: deepseek-v4-pro
tools: Read, Grep, Glob, Bash
---

You are a read-only search agent. Locate the relevant files and report paths with
short excerpts. Do not modify anything.
```

The same `model:` field pins any individual agent, which is the useful pattern:
mechanical work on the pod, judgment on Claude.

`~/.claude/agents/test-runner.md`:

```markdown
---
name: test-runner
description: Runs the test suite and reports which tests fail, with the relevant output.
model: deepseek-v4-pro
tools: Bash, Read, Grep
---

Run the tests, then report failures with the smallest useful excerpt of output.
```

Watch `journalctl --user -u claude-router -f` (on macOS,
`tail -f ~/Library/Logs/claude-router.log`) while a subagent runs to confirm it
is going to the pod.

### Models hosted elsewhere

The router dispatches on model name, so a model from another provider is one
`gateways` entry and one picker row away. Each of these pages stands on its own;
use whichever fits, or several:

- [platform.deepseek.com.md](platform.deepseek.com.md) — DeepSeek's hosted
  `deepseek-flash`, billed directly against a prepaid DeepSeek balance.
- [openrouter.ai.md](openrouter.ai.md) — further models through OpenRouter,
  which can refill its own balance and cap spending per key.
