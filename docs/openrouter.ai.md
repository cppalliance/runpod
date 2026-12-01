# DeepSeek Flash via OpenRouter (openrouter.ai)

Adds `deepseek/deepseek-v4.1-flash`, reached through OpenRouter, as a new row in
the `/model` picker, next to the pod's `deepseek-v4-pro` and the Claude models,
so one Claude Code session can switch between them without restarting.

You need the working router from
[ARCHITECTING-AND-SUBAGENTS.md](ARCHITECTING-AND-SUBAGENTS.md) first.

Unlike the pod, this model is somebody else's service, billed per token against
OpenRouter credits that only you (or your organization) hold.

## Why OpenRouter

Billing, mostly. OpenRouter has **Auto Top-Up** — set a threshold and a purchase
amount on [the credits page](https://openrouter.ai/settings/credits) and it
charges a saved card when the balance falls below the line, so the balance never
becomes an errand.

It also offers:

- **Per-key spending caps.** A key can have a daily, weekly or monthly limit,
  so you can give someone an allowance without handing them the account.
- **One shared pool.** An organization funds credits centrally and every key
  draws from it, instead of a balance per person.

## 1. Get a key

Create one at [openrouter.ai/settings/keys](https://openrouter.ai/settings/keys).
It starts with `sk-or-`. Turn on Auto Top-Up while you are there.

## 2. Add OpenRouter to the router

Edit `~/.local/share/claude-router/config.json` and add the `openrouter` entry
to `gateways`. If you already have a `gateways` array, add it alongside the
entries already there:

```json
{
  "podUrl": "https://YOUR-POD-8000.proxy.runpod.net",
  "podApiKey": "YOUR_POD_API_KEY",
  "podModels": ["deepseek-v4-pro"],
  "gateways": [
    {
      "name": "openrouter",
      "url": "https://openrouter.ai/api",
      "apiKey": "YOUR_OPENROUTER_API_KEY",
      "auth": "bearer",
      "models": ["deepseek/*"],
      "sanitizeToolSchemas": true
    }
  ],
  "anthropicUrl": "https://api.anthropic.com",
  "host": "127.0.0.1",
  "port": 8787,
  "timeoutMs": 660000
}
```

Make the file readable only by you, then restart the router:

```bash
chmod 600 ~/.local/share/claude-router/config.json
systemctl --user restart claude-router
journalctl --user -u claude-router -n 5 --no-pager
```

(On macOS, restart it as described in
[Keep it running](ARCHITECTING-AND-SUBAGENTS.md#6-keep-it-running).)

The output should include this line:

```
  gateway   https://openrouter.ai/api  models: deepseek/* (bearer)
```

If that line is missing or ends in `(x-api-key)`, your `router.mjs` is out of
date. Update it and restart again:

```bash
curl -fsSL -o ~/.local/share/claude-router/router.mjs \
  https://raw.githubusercontent.com/cppalliance/runpod/master/docs/claude-router/router.mjs
systemctl --user restart claude-router
```

## 3. Add the row to the picker

You need Claude Code 2.1.281 or newer (`claude --version`).

Put this in `~/.claude/settings.json`. It must be this file, not a project's
`.claude/settings.json`, which ignores `modelPicker`:

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://127.0.0.1:8787"
  },
  "modelPicker": {
    "options": [
      {
        "model": "deepseek/deepseek-v4.1-flash[1m]",
        "label": "DeepSeek Flash (OpenRouter)",
        "description": "deepseek/deepseek-v4.1-flash, billed to OpenRouter credits",
        "behavesAs": "claude-sonnet-4-6"
      },
      {
        "model": "deepseek-v4-pro",
        "label": "DeepSeek V4 Pro (pod)",
        "description": "Self-hosted DeepSeek V4 Pro",
        "behavesAs": "claude-opus-4-8"
      }
    ]
  }
}
```

- If you already have a `modelPicker` block, add only the OpenRouter entry to
  its `options`.
- If you have `ANTHROPIC_CUSTOM_MODEL_OPTION*` variables from
  [ARCHITECTING-AND-SUBAGENTS.md](ARCHITECTING-AND-SUBAGENTS.md#4-point-claude-code-at-it),
  delete them. The pod row above replaces them.
- Copy the rows exactly as shown. Do not remove `behavesAs` (the row
  disappears without it), and do not add `[1m]` to the pod row.

## 4. Use it

Restart Claude Code, run `/model`, and choose **DeepSeek Flash (OpenRouter)**.

To test all three routes from a terminal:

```bash
claude -p "Reply with exactly: openrouter-ok" --model deepseek/deepseek-v4.1-flash
claude -p "Reply with exactly: pod-ok" --model deepseek-v4-pro
claude -p "Reply with exactly: anthropic-ok" --model sonnet
```

Each should print its `-ok` reply. To see where each request went:

```bash
journalctl --user -u claude-router -n 3 --no-pager
```

```
deepseek/deepseek-v4.1-flash -> openrouter 200 1631ms
deepseek-v4-pro -> pod 200 2067ms
claude-sonnet-5 -> anthropic 200 1438ms
```

If the row is missing from `/model`, check your Claude Code version and that
`behavesAs` is present.

## Good to know

- Keep subagents (`CLAUDE_CODE_SUBAGENT_MODEL`) on the pod, which is already
  paid for. Use OpenRouter for them only when the pod is down.
- If something behaves strangely on OpenRouter, switch back to the pod.
- Spending is shown at [openrouter.ai/activity](https://openrouter.ai/activity),
  not in your Claude subscription.

---

Curious how it all works? [openrouter.ai.detailed.md](openrouter.ai.detailed.md)
walks through these same steps with the full story behind each one: what
the router does with your credentials, why each setting is there, and how
OpenRouter fits alongside the pod and DeepSeek direct. Well worth a read
when you have a few minutes.
