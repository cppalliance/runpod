All these steps are now possible via the script at [docs/scripts/claude-code-setup.sh](scripts/claude-code-setup.sh). Just run the script.

# OpenRouter (openrouter.ai)

Adds further models, reached through OpenRouter, as new rows in the `/model`
picker. They sit next to the pod's `deepseek-v4-pro` and the Claude models, so
one Claude Code session can switch between them without restarting.

The router this page extends is built in
[ARCHITECTING-AND-SUBAGENTS.md](ARCHITECTING-AND-SUBAGENTS.md). Read that first
if you have not — this page assumes a working router, a `deepseek-v4-pro` row in
your picker, and the `env` block it describes.

Unlike the pod, these models are somebody else's service, billed per token
against OpenRouter credits that only you (or your organization) hold.

## Why these models

The Alliance recommends Flash-tier models for most interactive work: fast,
cheap, and good enough, with the pod's V4 Pro and the Claude models available
for heavier lifting. Every model OpenRouter offers is listed at
[openrouter.ai/models](https://openrouter.ai/models).

- **DeepSeek V4.1 Flash** is DeepSeek's current Flash model and the obvious
  pick in that family, and by far the cheapest model here.
- **Claude Haiku 5.5** is the cheap Claude model. It is not in the picker —
  nothing selects it as a working model — but it is what auto mode's safety
  checks run on by default: a Claude model judging the actions, at $0.10 per
  million input tokens. See step 3.
- **Gemini 3.8 Flash** is the newest model in Google's Flash line, which Google
  describes as its most capable Flash yet for coding and agentic work. It has a
  1M-token window and supports tool calls, which Claude Code depends on.
- **Gemini 4 Hydrogen, Neon and Carbon** are Google's newest models, released
  in November 2026 under codenames rather than version numbers. Hydrogen is the
  high-efficiency workhorse of the family, Neon the fast mid-priced coding and
  agent model, and Carbon a frontier model for the hardest coding and reasoning
  work. All three have a 1M-token window and support tool calls, and all cost
  more than the Flash models, so reach for them when a Flash model is stuck.
  (Gemini 4 Argon, Google's earlier flagship, is priced like Carbon and is left
  out; Gemini Omni Flash is a video model and cannot call tools.)

This list is not fixed: models are added as better ones appear, and the steps
below work the same for any of them. Having models from more than one vendor
also gives you a fallback when one of them is slow or misbehaving.

Prices per million tokens on OpenRouter, December 2026:

| Model | Input | Output | Context |
| --- | --- | --- | --- |
| `deepseek/deepseek-v4.1-flash` | $0.05 | $0.48 | 1,048,576 |
| `google/gemini-3.8-flash` | $0.83 | $4.12 | 1,048,576 |
| `google/gemini-4-hydrogen` | $1.50 | $7.50 | 1,048,576 |
| `google/gemini-4-neon` | $3.00 | $15.00 | 1,048,576 |
| `google/gemini-4-carbon` | $4.00 | $20.00 | 1,048,576 |
| `anthropic/claude-haiku-5-5` | $0.10 | $0.50 | 1,000,000 |

## Why OpenRouter

Billing, mostly. OpenRouter has **Auto Top-Up** — set a threshold and a purchase
amount on [the credits page](https://openrouter.ai/settings/credits) and it
charges a saved card when the balance falls below the line, so the balance never
becomes an errand.

It also offers:

- **Per-key spending caps.** An OpenRouter key can carry a `limit` and a
  `limit_reset` of daily, weekly or monthly, and requests past it get a `403`.
  This is the answer to giving someone an allowance without handing them the
  account.
- **One shared pool.** An organization funds credits centrally and every key
  draws from it, instead of a balance per person.

The cost is an extra hop and a small routing markup, and that OpenRouter may
serve a model from any of several providers unless you pin one.

## 1. Get a key

Create one at [openrouter.ai/settings/keys](https://openrouter.ai/settings/keys);
it starts `sk-or-`. Turn on Auto Top-Up while you are there.

## 2. Add the gateway to the router

The router dispatches by model name, so a new model needs a new destination.
OpenRouter speaks the Anthropic Messages format at `https://openrouter.ai/api`
— the same shape the pod uses — but authenticates with a bearer token rather
than `x-api-key`, hence `"auth": "bearer"`.

Add a `gateways` entry to `~/.local/share/claude-router/config.json`. If the
file already has a `gateways` array, add this as a new entry in it and leave the
others alone:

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
      "models": ["deepseek/*", "google/*", "anthropic/*"],
      "sanitizeToolSchemas": true
    }
  ],
  "anthropicUrl": "https://api.anthropic.com",
  "host": "127.0.0.1",
  "port": 8787,
  "timeoutMs": 660000
}
```

The file holds more than one key now, so keep it readable only by you
(`chmod 600 ~/.local/share/claude-router/config.json`).

`deepseek/*`, `google/*` and `anthropic/*` are prefix matches, the same rule
`podModels` uses. OpenRouter names every model `vendor/model` — Gemini's vendor prefix is
`google/`, not `gemini/` — so neither can collide with the pod's
`deepseek-v4-pro` (and the pod is matched first anyway); other gateways are
tried in the order they appear. Using vendor prefixes rather than single model
IDs is deliberate: switching to a newer Gemini or DeepSeek model later is a
picker change and nothing else. Add `openai/*`, `qwen/*` or whatever else you
want to reach the same way.

Behind the scenes, the router drops the Anthropic credentials your session
carries, sends the OpenRouter key as `Authorization: Bearer`, and forwards only
the model names you listed. Your Claude subscription and its OAuth credentials
never reach OpenRouter, and the OpenRouter key never reaches Anthropic.

`sanitizeToolSchemas` works around stricter validators upstream. Neither
DeepSeek nor Gemini accepts every JSON Schema feature that the Anthropic API
does, and DeepSeek in particular refuses some of the schema Claude Code uses to
describe built-in tools; one bad tool fails the whole request:

```
400 Invalid schema for function 'Artifact':
{"type":"string","minLength":1,"maxLength":1024,"pattern":"^[^\0]*$"}
is not valid under any of the schemas listed in the 'anyOf' keyword
```

With the flag on, the router strips length, pattern and range constraints from
`tools[].input_schema` for this gateway only — the pod and Anthropic keep the
schemas the client sent. Tools lose a little of the guidance that tells the model
what a valid value looks like; they do not change shape, and Claude Code still
checks arguments its own way. The flag covers every model on the gateway, so
every OpenRouter model here gets it.

(Optional) If your `router.mjs` is out of date, get a fresh copy. A router that
predates `"auth"` sends the key as `x-api-key`, which OpenRouter rejects:

```bash
curl -fsSL -o ~/.local/share/claude-router/router.mjs \
  https://raw.githubusercontent.com/cppalliance/runpod/master/docs/claude-router/router.mjs
```

Restart the router and confirm it (on macOS, see
[Keep it running](ARCHITECTING-AND-SUBAGENTS.md#6-keep-it-running) for the
`launchctl` equivalent):

```bash
systemctl --user restart claude-router
journalctl --user -u claude-router -n 5 --no-pager
```

The banner should now carry a `gateway` line for OpenRouter, alongside any
others you have configured:

```
claude-router listening on http://127.0.0.1:8787
  pod       https://YOUR-POD-8000.proxy.runpod.net  models: deepseek-v4-pro
  gateway   https://openrouter.ai/api  models: deepseek/*, google/* (bearer)
  anthropic https://api.anthropic.com (client credentials forwarded untouched)
```

If it shows `(x-api-key)` instead of `(bearer)`, or no gateway line at all, your
`router.mjs` is out of date — fetch it as above and restart.

## 3. Add the rows to the picker

`ANTHROPIC_CUSTOM_MODEL_OPTION` holds one model, so more than one custom model
needs the `modelPicker` setting.

If you already have a `modelPicker` block, add these entries to its `options`:

```json
{
  "model": "deepseek/deepseek-v4.1-flash[1m]",
  "label": "DeepSeek Flash (OpenRouter)",
  "description": "deepseek/deepseek-v4.1-flash, billed to OpenRouter credits",
  "behavesAs": "claude-sonnet-4-6"
},
{
  "model": "google/gemini-3.8-flash[1m]",
  "label": "Gemini Flash (OpenRouter)",
  "description": "google/gemini-3.8-flash, billed to OpenRouter credits",
  "behavesAs": "claude-sonnet-4-6"
},
{
  "model": "google/gemini-4-hydrogen[1m]",
  "label": "Gemini 4 Hydrogen (OpenRouter)",
  "description": "google/gemini-4-hydrogen, billed to OpenRouter credits",
  "behavesAs": "claude-sonnet-4-6"
},
{
  "model": "google/gemini-4-neon[1m]",
  "label": "Gemini 4 Neon (OpenRouter)",
  "description": "google/gemini-4-neon, billed to OpenRouter credits",
  "behavesAs": "claude-sonnet-4-6"
},
{
  "model": "google/gemini-4-carbon[1m]",
  "label": "Gemini 4 Carbon (OpenRouter)",
  "description": "google/gemini-4-carbon, billed to OpenRouter credits",
  "behavesAs": "claude-opus-4-8"
}
```

If you do not, create one, list the pod there too, and drop the three
`ANTHROPIC_CUSTOM_MODEL_OPTION*` variables from
[ARCHITECTING-AND-SUBAGENTS.md](ARCHITECTING-AND-SUBAGENTS.md#4-point-claude-code-at-it):
one mechanism, no duplicate pod row. In `~/.claude/settings.json`:

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://127.0.0.1:8787",
    "CLAUDE_CODE_AUTO_MODE_SERVER": "0",
    "CLAUDE_CODE_AUTO_MODE_MODEL": "anthropic/claude-haiku-5-5"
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
        "model": "google/gemini-3.8-flash[1m]",
        "label": "Gemini Flash (OpenRouter)",
        "description": "google/gemini-3.8-flash, billed to OpenRouter credits",
        "behavesAs": "claude-sonnet-4-6"
      },
      {
        "model": "google/gemini-4-hydrogen[1m]",
        "label": "Gemini 4 Hydrogen (OpenRouter)",
        "description": "google/gemini-4-hydrogen, billed to OpenRouter credits",
        "behavesAs": "claude-sonnet-4-6"
      },
      {
        "model": "google/gemini-4-neon[1m]",
        "label": "Gemini 4 Neon (OpenRouter)",
        "description": "google/gemini-4-neon, billed to OpenRouter credits",
        "behavesAs": "claude-sonnet-4-6"
      },
      {
        "model": "google/gemini-4-carbon[1m]",
        "label": "Gemini 4 Carbon (OpenRouter)",
        "description": "google/gemini-4-carbon, billed to OpenRouter credits",
        "behavesAs": "claude-opus-4-8"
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

`CLAUDE_CODE_AUTO_MODE_MODEL` runs auto mode's safety checks on Claude Haiku
5.5 on OpenRouter, so auto mode keeps working after your Claude allowance runs
out. See
[ARCHITECTING-AND-SUBAGENTS.md](ARCHITECTING-AND-SUBAGENTS.md#4-point-claude-code-at-it).

`behavesAs` is what makes a row appear at all. Claude Code drops a picker row
whose model its catalog does not know, and it knows none of these; naming a
model it does know lends that model's client-side handling — prompt profile,
capability and effort defaults. It changes neither the label nor the model ID
sent, so the router still sees `deepseek/deepseek-v4.1-flash`,
`google/gemini-4-carbon`, `deepseek-v4-pro` and so on. The Claude models chosen
mirror DeepSeek's own mapping, where `claude-sonnet*` means Flash and
`claude-opus*` means V4 Pro. Gemini Flash, Hydrogen and Neon get Sonnet;
Carbon, a frontier model, gets Opus.

Without it the row is simply absent, with nothing printed to say why — and a
model that has no row is still reachable with `--model`, which makes the gap
easy to miss.

`[1m]` claims the 1,048,576-token window every OpenRouter model here has;
Claude Code strips the suffix
before the ID goes upstream. Do not copy it to the pod row: the pod is a vLLM
started with `--max-model-len 393216`, so claiming 1M there would overrun the
server late in a long session.

Put `modelPicker` in `~/.claude/settings.json` even if your `env` block lives in
a project's `.claude/settings.json`: Claude Code reads this key from user and
managed settings only, so a project-level copy is ignored. It needs Claude Code
2.1.242 or newer, and `behavesAs` 2.1.281. `replaceBuiltInOptions` is left off,
so the rows are added after the built-in models.

## 4. Use it

Restart Claude Code and run `/model`. The OpenRouter models appear underneath
the built-in ones. If a row is missing, `behavesAs` is the first thing to
check.

```bash
claude -p "Reply with exactly: deepseek-ok" --model deepseek/deepseek-v4.1-flash
claude -p "Reply with exactly: gemini-ok" --model google/gemini-3.8-flash
claude -p "Reply with exactly: hydrogen-ok" --model google/gemini-4-hydrogen
claude -p "Reply with exactly: neon-ok" --model google/gemini-4-neon
claude -p "Reply with exactly: carbon-ok" --model google/gemini-4-carbon
claude -p "Reply with exactly: pod-ok" --model deepseek-v4-pro
claude -p "Reply with exactly: anthropic-ok" --model sonnet
```

The router prints one line per request, so you can see where each went:

```
deepseek/deepseek-v4.1-flash -> openrouter 200 1631ms
google/gemini-3.8-flash -> openrouter 200 1187ms
google/gemini-4-hydrogen -> openrouter 200 1402ms
google/gemini-4-neon -> openrouter 200 1655ms
google/gemini-4-carbon -> openrouter 200 2310ms
deepseek-v4-pro -> pod 200 2067ms
claude-sonnet-5 -> anthropic 200 1438ms
```

## Notes

**Provider routing.** OpenRouter can serve a model from several hosts, each
with its own price, latency and uptime, and you get whichever it picks unless
you pin one on the model's OpenRouter page.

**Which to pick.** DeepSeek Flash costs a fraction of everything else here, so
it is the better default for long sessions. Gemini is the second opinion: a different
vendor's model, useful when DeepSeek is slow or stuck on a problem. Start with
Gemini Flash; step up to Hydrogen, then Neon, then Carbon as the problem gets
harder, since each costs more than the last.

**Not a supported configuration.** OpenRouter's own Claude Code guide says the
integration is "only guaranteed to work with the Anthropic first-party provider"
and that non-Anthropic models are not supported through the Anthropic endpoint.
It does work; it is just not a promise anyone has made. When something behaves
strangely, try another model, and the pod remains the route to trust.

**Subagents.** `CLAUDE_CODE_SUBAGENT_MODEL` accepts
any of the OpenRouter model IDs (for example `deepseek/deepseek-v4.1-flash`)
like any other name, but subagents are the
high-volume path and the pod is already paid for. Keep them on `deepseek-v4-pro`
unless the pod is down.

**Billing.** Spend appears at
[openrouter.ai/activity](https://openrouter.ai/activity), filterable by model,
provider and key. It does not appear in your Claude subscription.

**Direct from DeepSeek instead.** The DeepSeek model is also sold directly by
DeepSeek — prepaid, cheaper and one hop shorter — as
[platform.deepseek.com.md](platform.deepseek.com.md) describes. The two
gateways do not overlap, so both rows can sit in the picker at once if you want
a fallback.

---

Just want it running? [openrouter.ai.md](openrouter.ai.md) has the same steps
with only the commands and settings, and none of the commentary.
