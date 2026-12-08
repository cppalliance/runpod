#!/usr/bin/env bash
#
# opencode-setup.sh — set up opencode with the claude-router and auto mode.
#
# The opencode counterpart of claude-code-setup.sh. It does not touch ~/.claude
# and does not need Claude Code, so both can be used on the same machine: they
# share one claude-router (same config, same service) and each has its own
# client configuration.
#
# It asks for the pod URL, the pod API key and an OpenRouter key, then writes:
#   ~/.local/share/claude-router/router.mjs
#   ~/.local/share/claude-router/config.json
#   ~/.config/opencode/opencode.json            (or .jsonc if that exists)
#   ~/.config/opencode/auto-approve.json
#   ~/.config/opencode/agents/Explore.md        (only with SUBAGENTS_ON_POD=1)
#   ~/.config/opencode/agents/test-runner.md    (only with SUBAGENTS_ON_POD=1)
#   ~/.config/systemd/user/claude-router.service             (Linux)
#   ~/Library/LaunchAgents/org.cppalliance.claude-router.plist (macOS)
# installs OpenCode V2 if it is missing, starts the router as a service, and
# registers the pod's Brave MCP server.
#
# PATH: if the install directory is not on PATH, the script offers (as its last
# step) to add it to your shell's startup file, or prints the line to add
# yourself. When it is already on PATH, nothing is printed.
#
# Auto mode. Claude Code reviews tool calls with a classifier model. opencode's
# native --auto only approves everything that is not denied, so this script uses
# the community plugin jdjkelly/opencode-auto-approve instead: every allowed
# tool call is judged by an LLM before it runs, and a blocked call comes back to
# the agent as a tool error with the judge's reason. The plugin is declared in
# opencode.json and installed by opencode on first start; no separate step.
# Deny and ask permission rules still take precedence over the classifier.
#
# A file that does not exist yet is created. A file that exists and differs asks
# first: overwrite it (the old one is kept as FILE.bak.<timestamp>), or write the
# new version to FILE.new and merge the two yourself. opencode.json is built
# from your current file plus the additions, so other settings are carried over.
#
# Safe to run again: it offers the values already in config.json as defaults,
# and files that would not change are left alone.
#
# Subagents on the pod (off by default):
#   SUBAGENTS_ON_POD=1 bash docs/scripts/opencode-setup.sh
# also writes Explore and test-runner agents pinned to the pod.
#
# Environment overrides:
#   OPENCODE_CONFIG_DIR   config directory (default ~/.config/opencode)
#   OPENCODE_PLUGIN_REF  plugin to install (default github:jdjkelly/opencode-auto-approve)
#   JUDGE_MODEL_ID        classifier model (default deepseek/deepseek-v4.1-flash)
#   JUDGE2_MODEL_ID       second-stage classifier (default google/gemini-4-carbon)
#   AUTO_APPROVE_LOG      mirror classifier decisions to this file (off by default)
#
# Requires: bash, curl, Node.js 18+, Linux (systemd) or macOS.

set -euo pipefail

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

ROUTER_URL="https://raw.githubusercontent.com/cppalliance/runpod/master/docs/claude-router/router.mjs"
ROUTER_DIR="${CLAUDE_ROUTER_DIR:-$HOME/.local/share/claude-router}"
OC_DIR="${OPENCODE_CONFIG_DIR:-$HOME/.config/opencode}"
POD_MODEL="deepseek-v4-pro"
SUBAGENTS_ON_POD="${SUBAGENTS_ON_POD:-0}"   # 1 = send subagents to the pod (see the top of this file)
OPENCODE_PLUGIN_REF="${OPENCODE_PLUGIN_REF:-github:jdjkelly/opencode-auto-approve}"
JUDGE_MODEL_ID="${JUDGE_MODEL_ID:-deepseek/deepseek-v4.1-flash}"
JUDGE2_MODEL_ID="${JUDGE2_MODEL_ID:-google/gemini-4-carbon}"
AUTO_APPROVE_LOG="${AUTO_APPROVE_LOG:-}"   # decision log path; empty = off (edit to enable)
DEFAULT_MODEL="claude-router/deepseek/deepseek-v4.1-flash"
PROVIDER_ID="claude-router"
MIN_NODE_MAJOR=18
MIN_OPENCODE_VERSION="2.0.2"   # auto-approve plugin: permission.evaluate, session.panel, RPC
SERVICE_LABEL="org.cppalliance.claude-router"
TS="$(date +%Y%m%d-%H%M%S)"

SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Results, for the summary at the end.
CREATED=()
UNCHANGED=()
OVERWRITTEN=()
NEW_FILES=()
WARNINGS=()

# ---------------------------------------------------------------------------
# Output and prompts
# ---------------------------------------------------------------------------

if [[ -t 1 ]]; then
  B=$'\033[1m'; R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; C=$'\033[36m'; N=$'\033[0m'
else
  B=""; R=""; G=""; Y=""; C=""; N=""
fi

step() { printf '\n%s==> %s%s\n' "$B$C" "$*" "$N"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s✓%s %s\n' "$G" "$N" "$*"; }
warn() { printf '    %s!%s %s\n' "$Y" "$N" "$*"; WARNINGS+=("$*"); }
die()  { printf '\n%sError:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

# Prompts read from the terminal, so this also works as `curl ... | bash`.
[[ -r /dev/tty ]] || die "this script is interactive and needs a terminal."

ask() {        # ask "Question" [default]  -> answer on stdout
  local q=$1 def=${2:-} a
  if [[ -n $def ]]; then
    read -r -p "    $q [$def]: " a </dev/tty || die "no input"
    printf '%s' "${a:-$def}"
  else
    read -r -p "    $q: " a </dev/tty || die "no input"
    printf '%s' "$a"
  fi
}

ask_secret() { # ask_secret "Question" [has_default]  -> answer on stdout (empty = keep default)
  local q=$1 a
  read -r -s -p "    $q: " a </dev/tty || die "no input"
  printf '\n' >/dev/tty
  printf '%s' "$a"
}

ask_yn() {     # ask_yn "Question" Y|N  -> exit status
  local q=$1 def=${2:-N} hint a
  if [[ $def == Y ]]; then hint="Y/n"; else hint="y/N"; fi
  while true; do
    read -r -p "    $q [$hint] " a </dev/tty || die "no input"
    a=${a:-$def}
    case $a in
      [Yy]|[Yy][Ee][Ss]) return 0 ;;
      [Nn]|[Nn][Oo])     return 1 ;;
    esac
  done
}

mask() { # show only the start and end of a secret
  local s=$1
  if (( ${#s} > 12 )); then printf '%s…%s' "${s:0:6}" "${s: -4}"; else printf '****'; fi
}

trim() { local s=$1; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

version_ge() { # version_ge 2.4.6 2.0.2
  local -a a b
  local i x y
  IFS=. read -r -a a <<<"$1"
  IFS=. read -r -a b <<<"$2"
  for i in 0 1 2; do
    x=${a[$i]:-0}; y=${b[$i]:-0}
    x=${x%%[!0-9]*}; y=${y%%[!0-9]*}
    x=${x:-0}; y=${y:-0}
    if (( 10#$x > 10#$y )); then return 0; fi
    if (( 10#$x < 10#$y )); then return 1; fi
  done
  return 0
}

# ---------------------------------------------------------------------------
# install_file SRC TARGET MODE
#
# Creates TARGET from SRC. If TARGET exists and differs, asks whether to
# overwrite it (keeping a .bak) or to write TARGET.new for a manual merge.
# ---------------------------------------------------------------------------

install_file() {
  local src=$1 target=$2 mode=$3
  mkdir -p "$(dirname "$target")"

  if [[ ! -e $target ]]; then
    cp "$src" "$target"
    chmod "$mode" "$target"
    ok "Created $target"
    CREATED+=("$target")
    return
  fi

  if cmp -s "$src" "$target"; then
    chmod "$mode" "$target"
    ok "Unchanged $target (already up to date)"
    UNCHANGED+=("$target")
    return
  fi

  printf '\n'
  printf '    %s%s already exists and is different from the version this script generates.%s\n' "$Y" "$target" "$N"
  info "  y = OVERWRITE it. Your current file is kept as $target.bak.$TS"
  info "  n = leave it alone and write the new version to $target.new;"
  info "      you then merge the two files yourself."
  if ask_yn "Overwrite $target?" N; then
    cp -p "$target" "$target.bak.$TS"
    cp "$src" "$target"
    chmod "$mode" "$target"
    ok "Overwrote $target (previous version: $target.bak.$TS)"
    OVERWRITTEN+=("$target")
  else
    cp "$src" "$target.new"
    chmod "$mode" "$target.new"
    ok "Wrote $target.new — merge it into $target yourself"
    NEW_FILES+=("$target")
  fi
}

# ---------------------------------------------------------------------------
# 0. Prerequisites
# ---------------------------------------------------------------------------

printf '%sOpenCode + claude-router + auto-approve setup%s\n' "$B" "$N"
info "Sets up the pod model, the OpenRouter models, the router service, the"
info "auto-approve classifier and Brave web search for opencode. Claude Code is"
info "not touched; both clients can share this router on the same machine."

step "Checking prerequisites"

OS="$(uname -s)"
case $OS in
  Linux|Darwin) ok "Operating system: $OS" ;;
  *) die "unsupported operating system '$OS'. Linux and macOS are supported." ;;
esac

command -v curl >/dev/null || die "curl is required. Install it and run this script again."
ok "curl found"

if ! command -v node >/dev/null; then
  if [[ $OS == Darwin ]]; then
    die "Node.js $MIN_NODE_MAJOR+ is required. Install it (e.g. 'brew install node') and run this script again."
  else
    die "Node.js $MIN_NODE_MAJOR+ is required. Install it (e.g. 'sudo apt install nodejs', or from https://nodejs.org) and run this script again."
  fi
fi
NODE_BIN="$(command -v node)"
NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
(( NODE_MAJOR >= MIN_NODE_MAJOR )) || die "Node.js $MIN_NODE_MAJOR+ is required; $NODE_BIN is $(node --version)."
ok "Node.js $(node --version) at $NODE_BIN"

PATH_AT_START=$PATH   # what this terminal has, before we add the install dir
# Where the opencode installer and npm put binaries.
export PATH="$HOME/.opencode/bin:$HOME/.local/bin:$PATH"
if command -v npm >/dev/null 2>&1; then
  NPM_PREFIX="$(npm prefix -g 2>/dev/null || true)"
  [[ -n $NPM_PREFIX ]] && export PATH="$NPM_PREFIX/bin:$PATH"
fi

oc_version_of() { "$1" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true; }

detect_oc() {
  local cand v
  for cand in opencode opencode2; do
    if command -v "$cand" >/dev/null 2>&1; then
      v="$(oc_version_of "$cand")"
      if [[ -n $v ]] && version_ge "$v" "$MIN_OPENCODE_VERSION"; then
        OC_BIN="$(command -v "$cand")"; OC_VERSION="$v"
        return 0
      fi
    fi
  done
  return 1
}

OC_BIN=""
OC_VERSION=""
if ! detect_oc; then
  for cand in opencode2 opencode; do
    command -v "$cand" >/dev/null 2>&1 && info "Found $cand $(oc_version_of "$cand") (older than $MIN_OPENCODE_VERSION)."
  done

  # npm first: the official package, installed user-local, needs no sudo and
  # does not pipe a remote script into a shell.
  if command -v npm >/dev/null 2>&1; then
    info "Installing OpenCode V2 from npm into \$HOME/.local..."
    npm install -g --prefix "$HOME/.local" @opencode/cli || warn "npm install -g @opencode/cli failed."
    hash -r
    detect_oc || true
  fi

  # Fallback: the official installer.
  if [[ -z $OC_BIN ]]; then
    info "Trying the official installer (https://opencode.ai/v2/install)..."
    if curl -fsSL https://opencode.ai/v2/install | bash; then
      hash -r
      detect_oc || true
    else
      warn "The opencode installer failed."
    fi
  fi
fi

[[ -n $OC_BIN ]] || die "could not install OpenCode $MIN_OPENCODE_VERSION+. Install it from https://opencode.ai and run this script again."
ok "OpenCode $OC_VERSION at $OC_BIN"
BIN_DIR="$(dirname "$OC_BIN")"

# The global config opencode reads: prefer an existing .jsonc over .json.
OC_CONFIG=""
for f in "$OC_DIR/opencode.jsonc" "$OC_DIR/opencode.json"; do
  [[ -f $f ]] && { OC_CONFIG="$f"; break; }
done
[[ -n $OC_CONFIG ]] || OC_CONFIG="$OC_DIR/opencode.json"
info "Config file: $OC_CONFIG"

# ---------------------------------------------------------------------------
# 1. Ask for the keys
# ---------------------------------------------------------------------------

CONFIG="$ROUTER_DIR/config.json"
CUR_POD_URL=""; CUR_POD_KEY=""; CUR_OR_KEY=""
if [[ -f $CONFIG ]]; then
  # Offer the values from an earlier run as defaults.
  CUR_POD_URL="$(CONFIG="$CONFIG" node -e '
    try { const c = JSON.parse(require("fs").readFileSync(process.env.CONFIG, "utf8"));
          process.stdout.write(c.podUrl || ""); } catch {}' || true)"
  CUR_POD_KEY="$(CONFIG="$CONFIG" node -e '
    try { const c = JSON.parse(require("fs").readFileSync(process.env.CONFIG, "utf8"));
          process.stdout.write(c.podApiKey || ""); } catch {}' || true)"
  CUR_OR_KEY="$(CONFIG="$CONFIG" node -e '
    try { const c = JSON.parse(require("fs").readFileSync(process.env.CONFIG, "utf8"));
          const g = (c.gateways || []).find((g) => g && g.name === "openrouter");
          process.stdout.write((g && g.apiKey) || ""); } catch {}' || true)"
  # Ignore the placeholders from the example config.
  [[ $CUR_POD_URL == *YOUR-POD* ]] && CUR_POD_URL=""
  [[ $CUR_POD_KEY == YOUR_* ]] && CUR_POD_KEY=""
  [[ $CUR_OR_KEY == YOUR_* ]] && CUR_OR_KEY=""
fi

step "Pod URL"
info "Please enter the POD_URL provided by the administrator, or discuss this with them."
info "It looks like https://abc123-8000.proxy.runpod.net"
POD_URL="$(trim "$(ask "POD_URL" "$CUR_POD_URL")")"
[[ -n $POD_URL ]] || die "no POD_URL given. Ask your administrator for it, then run this script again."
POD_URL="${POD_URL%/}"
POD_URL="${POD_URL%/v1}"   # the router adds /v1/... itself
POD_URL="${POD_URL%/}"
[[ $POD_URL =~ ^https?:// ]] || die "POD_URL must start with https:// (got '$POD_URL')."
ok "POD_URL = $POD_URL"

step "Pod API key"
info "Please enter the API_KEY that goes with the POD_URL, also from the administrator."
if [[ -n $CUR_POD_KEY ]]; then
  info "Press Enter to keep the current key ($(mask "$CUR_POD_KEY"))."
fi
POD_KEY="$(trim "$(ask_secret "API_KEY (input hidden)")")"
POD_KEY="${POD_KEY:-$CUR_POD_KEY}"
[[ -n $POD_KEY ]] || die "no API_KEY given. Ask your administrator for it, then run this script again."
ok "API_KEY = $(mask "$POD_KEY")"

info "Checking the pod URL and key..."
POD_STATUS="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
  -H @<(printf 'Authorization: Bearer %s\n' "$POD_KEY") "$POD_URL/v1/models" 2>/dev/null || true)"
if [[ $POD_STATUS == 200 ]]; then
  ok "The pod answered (HTTP 200)"
else
  warn "The pod did not answer with HTTP 200 (got '${POD_STATUS:-no response}'). The URL or key may be wrong, or the pod may be stopped."
  ask_yn "Continue anyway?" N || die "stopped. Check POD_URL and API_KEY with your administrator."
fi

step "OpenRouter API key"
info "OpenRouter serves the other models, billed to your OpenRouter credits."
info "To get a key: sign in at https://openrouter.ai, open https://openrouter.ai/settings/keys"
info "and choose 'Create API Key'. It starts with sk-or-. Add credits (and turn on"
info "Auto Top-Up) at https://openrouter.ai/settings/credits."
if [[ -n $CUR_OR_KEY ]]; then
  info "Press Enter to keep the current key ($(mask "$CUR_OR_KEY"))."
fi
OR_KEY="$(trim "$(ask_secret "OpenRouter API key (input hidden)")")"
OR_KEY="${OR_KEY:-$CUR_OR_KEY}"
[[ -n $OR_KEY ]] || die "no OpenRouter key given. Create one at https://openrouter.ai/settings/keys, then run this script again."
[[ $OR_KEY == sk-or-* ]] || warn "That key does not start with sk-or-; OpenRouter keys normally do."
ok "OpenRouter key = $(mask "$OR_KEY")"

info "Checking the OpenRouter key..."
OR_STATUS="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
  -H @<(printf 'Authorization: Bearer %s\n' "$OR_KEY") https://openrouter.ai/api/v1/key 2>/dev/null || true)"
if [[ $OR_STATUS == 200 ]]; then
  ok "OpenRouter accepted the key"
else
  warn "OpenRouter did not accept the key (HTTP '${OR_STATUS:-no response}')."
  ask_yn "Continue anyway?" N || die "stopped. Check the key at https://openrouter.ai/settings/keys."
fi

# ---------------------------------------------------------------------------
# 2. router.mjs
# ---------------------------------------------------------------------------

step "Router: $ROUTER_DIR/router.mjs"
if curl -fsSL --max-time 30 -o "$TMP/router.mjs" "$ROUTER_URL"; then
  info "Downloaded the latest router.mjs from GitHub"
elif [[ -n $SCRIPT_DIR && -f $SCRIPT_DIR/../claude-router/router.mjs ]]; then
  cp "$SCRIPT_DIR/../claude-router/router.mjs" "$TMP/router.mjs"
  warn "Could not download router.mjs; using the copy in this repository instead."
else
  die "could not download $ROUTER_URL"
fi
node --check "$TMP/router.mjs" 2>/dev/null || die "the downloaded router.mjs is not valid JavaScript."
install_file "$TMP/router.mjs" "$ROUTER_DIR/router.mjs" 644

# ---------------------------------------------------------------------------
# 3. config.json
# ---------------------------------------------------------------------------

step "Router config: $CONFIG"
EXISTING="$CONFIG" POD_URL="$POD_URL" POD_KEY="$POD_KEY" OR_KEY="$OR_KEY" POD_MODEL="$POD_MODEL" node -e '
const fs = require("fs");
const e = process.env;
let c = {};
if (fs.existsSync(e.EXISTING)) {
  try { c = JSON.parse(fs.readFileSync(e.EXISTING, "utf8")); }
  catch { console.error("    ! " + e.EXISTING + " is not valid JSON; the new version starts from scratch."); c = {}; }
}
if (c === null || typeof c !== "object" || Array.isArray(c)) c = {};

c.podUrl = e.POD_URL;
c.podApiKey = e.POD_KEY;
const podModels = Array.isArray(c.podModels) ? c.podModels : [];
if (!podModels.includes(e.POD_MODEL)) podModels.push(e.POD_MODEL);
c.podModels = podModels;

const gateways = Array.isArray(c.gateways) ? c.gateways : [];
const ours = { name: "openrouter", url: "https://openrouter.ai/api", apiKey: e.OR_KEY,
               auth: "bearer", models: ["deepseek/*", "google/*", "anthropic/*"], sanitizeToolSchemas: true };
const i = gateways.findIndex((g) => g && g.name === "openrouter");
if (i >= 0) {
  const models = [...new Set([...(gateways[i].models || []), ...ours.models])];
  gateways[i] = { ...gateways[i], ...ours, models };
} else {
  gateways.push(ours);
}
c.gateways = gateways;

c.anthropicUrl ??= "https://api.anthropic.com";
c.host ??= "127.0.0.1";
c.port ??= 8787;
c.timeoutMs ??= 660000;

const order = ["podUrl", "podApiKey", "podModels", "gateways", "anthropicUrl", "host", "port", "timeoutMs"];
const out = {};
for (const k of order) out[k] = c[k];
for (const k of Object.keys(c)) if (!(k in out)) out[k] = c[k];
process.stdout.write(JSON.stringify(out, null, 2) + "\n");
' > "$TMP/config.json"
install_file "$TMP/config.json" "$CONFIG" 600
chmod 600 "$CONFIG" 2>/dev/null || true

ROUTER_HOST="$(node -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String(c.host))' "$TMP/config.json")"
ROUTER_PORT="$(node -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String(c.port))' "$TMP/config.json")"
case $ROUTER_HOST in 0.0.0.0|::|"") ROUTER_HOST=127.0.0.1 ;; esac
BASE_URL="http://$ROUTER_HOST:$ROUTER_PORT"

# ---------------------------------------------------------------------------
# 4. Run the router as a service, and restart it
# ---------------------------------------------------------------------------

step "Router service"
RESTART_CMD=""
LOGS_CMD=""

if [[ $OS == Linux ]] && command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then
  UNIT="$HOME/.config/systemd/user/claude-router.service"
  cat > "$TMP/claude-router.service" <<EOF
[Unit]
Description=claude-router
After=network-online.target

[Service]
Type=simple
ExecStart=$NODE_BIN %h/.local/share/claude-router/router.mjs
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF
  if [[ $ROUTER_DIR != "$HOME/.local/share/claude-router" ]]; then
    sed -i "s|%h/.local/share/claude-router/router.mjs|$ROUTER_DIR/router.mjs|" "$TMP/claude-router.service"
  fi
  install_file "$TMP/claude-router.service" "$UNIT" 644
  RESTART_CMD="systemctl --user restart claude-router"
  LOGS_CMD="journalctl --user -u claude-router -f"

  if [[ -f $UNIT ]]; then
    systemctl --user daemon-reload
    systemctl --user enable claude-router >/dev/null 2>&1 || warn "could not enable claude-router at login."
    if systemctl --user restart claude-router; then
      ok "claude-router is enabled and (re)started"
    else
      warn "claude-router did not start. See: journalctl --user -u claude-router -n 50"
    fi
  fi

  LINGER="$(loginctl show-user "${USER:-$(id -un)}" -p Linger --value 2>/dev/null || true)"
  if [[ $LINGER != yes ]]; then
    info "By default the router stops when you log out. If you work over SSH, it can"
    info "keep running while you are logged out (loginctl enable-linger)."
    if ask_yn "Keep the router running when you are not logged in?" N; then
      if loginctl enable-linger "${USER:-$(id -un)}"; then ok "Linger enabled"; else warn "loginctl enable-linger failed; you may need: sudo loginctl enable-linger ${USER:-$(id -un)}"; fi
    fi
  fi

elif [[ $OS == Darwin ]]; then
  DAEMON="/Library/LaunchDaemons/$SERVICE_LABEL.plist"
  AGENT="$HOME/Library/LaunchAgents/$SERVICE_LABEL.plist"
  if [[ -f $DAEMON ]]; then
    # Already set up to run without anyone logged in; restart that one.
    info "Found the LaunchDaemon $DAEMON (runs without anyone logged in); restarting it."
    RESTART_CMD="sudo launchctl kickstart -k system/$SERVICE_LABEL"
    LOGS_CMD="tail -f $HOME/Library/Logs/claude-router.log"
    if sudo launchctl kickstart -k "system/$SERVICE_LABEL"; then
      ok "claude-router restarted"
    else
      warn "could not restart the LaunchDaemon. Run: $RESTART_CMD"
    fi
  else
    mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
    cat > "$TMP/router.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$SERVICE_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$NODE_BIN</string>
    <string>$ROUTER_DIR/router.mjs</string>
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
    plutil -lint "$TMP/router.plist" >/dev/null || die "generated plist is invalid."
    install_file "$TMP/router.plist" "$AGENT" 644
    RESTART_CMD="launchctl kickstart -k gui/$(id -u)/$SERVICE_LABEL"
    LOGS_CMD="tail -f $HOME/Library/Logs/claude-router.log"

    # Reload so launchd picks up any change to the plist, then start.
    launchctl bootout "gui/$(id -u)/$SERVICE_LABEL" >/dev/null 2>&1 || true
    sleep 1
    if launchctl bootstrap "gui/$(id -u)" "$AGENT"; then
      launchctl kickstart -k "gui/$(id -u)/$SERVICE_LABEL" >/dev/null 2>&1 || true
      ok "claude-router LaunchAgent loaded and (re)started; it starts again at every login"
    else
      warn "launchctl bootstrap failed. Try: launchctl bootstrap gui/$(id -u) $AGENT"
    fi
    info "To keep it running with nobody logged in, see 'Running without anyone"
    info "logged in' in ARCHITECTING-AND-SUBAGENTS.md (needs sudo)."
  fi

else
  # Linux without a systemd user session (e.g. some containers, WSL without systemd).
  warn "No systemd user session found, so the router cannot be installed as a service."
  LOG="$ROUTER_DIR/router.log"
  RESTART_CMD="pkill -f '$ROUTER_DIR/router.mjs'; nohup node '$ROUTER_DIR/router.mjs' >> '$LOG' 2>&1 &"
  LOGS_CMD="tail -f $LOG"
  if pgrep -f "$ROUTER_DIR/router.mjs" >/dev/null 2>&1; then
    pkill -f "$ROUTER_DIR/router.mjs" || true
    sleep 1
  fi
  nohup "$NODE_BIN" "$ROUTER_DIR/router.mjs" >> "$LOG" 2>&1 &
  disown || true
  ok "Started the router in the background (log: $LOG)"
  info "It will not start again after a reboot; rerun this script or: $RESTART_CMD"
fi

# ---------------------------------------------------------------------------
# 5. Health check
# ---------------------------------------------------------------------------

step "Checking the router at $BASE_URL"
HEALTH=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  HEALTH="$(curl -s --max-time 15 "$BASE_URL/_router/health" 2>/dev/null || true)"
  [[ -n $HEALTH ]] && break
  sleep 1
done
if [[ -z $HEALTH ]]; then
  warn "The router is not answering at $BASE_URL. Logs: ${LOGS_CMD:-run node $ROUTER_DIR/router.mjs by hand to see errors}"
else
  if printf '%s' "$HEALTH" | POD_URL="$POD_URL" node -e '
    let s = ""; process.stdin.on("data", (d) => s += d).on("end", () => {
      const h = JSON.parse(s);
      const gw = (h.gateways || []).map((g) => g.name).join(", ") || "none";
      console.log("    pod: " + h.pod + "   gateways: " + gw);
      if (h.podUrl !== process.env.POD_URL) {
        console.log("    ! The router answering here uses podUrl " + h.podUrl + ", not " + process.env.POD_URL + ".");
        console.log("      An older router may still be running on this port with a different config.json.");
        process.exit(1);
      }
      process.exit(h.ok && (h.gateways || []).some((g) => g.name === "openrouter") ? 0 : 1);
    });'; then
    ok "Router is up, the pod answers, and the openrouter gateway is loaded"
  else
    warn "The router answered but is not fully healthy (see the line above). If config.json or router.mjs went to a .new file, merge it and run: $RESTART_CMD"
  fi
fi

# ---------------------------------------------------------------------------
# 6. opencode config: provider, models, plugin, Brave MCP
# ---------------------------------------------------------------------------

step "opencode config: $OC_CONFIG"
EXISTING="$OC_CONFIG" BASE_URL="$BASE_URL" POD_MODEL="$POD_MODEL" POD_URL="$POD_URL" POD_KEY="$POD_KEY" \
PROVIDER_ID="$PROVIDER_ID" PLUGIN_REF="$OPENCODE_PLUGIN_REF" DEFAULT_MODEL="$DEFAULT_MODEL" node -e '
const fs = require("fs");
const e = process.env;
const say = (m) => console.error("    ! " + m);

// JSONC -> JSON. Removes // and /* */ comments outside strings.
function stripComments(s) {
  let out = "", i = 0, inStr = false, esc = false;
  while (i < s.length) {
    const c = s[i], n = s[i + 1];
    if (inStr) {
      out += c;
      if (esc) esc = false;
      else if (c === "\\") esc = true;
      else if (c === "\"") inStr = false;
      i++; continue;
    }
    if (c === "\"") { inStr = true; out += c; i++; continue; }
    if (c === "/" && n === "/") { while (i < s.length && s[i] !== "\n") i++; out += "\n"; continue; }
    if (c === "/" && n === "*") { i += 2; while (i < s.length && !(s[i] === "*" && s[i + 1] === "/")) i++; i += 2; continue; }
    out += c; i++;
  }
  return out;
}

let c = {};
if (fs.existsSync(e.EXISTING)) {
  try { c = JSON.parse(stripComments(fs.readFileSync(e.EXISTING, "utf8"))); }
  catch { say(e.EXISTING + " is not valid JSON(C); the generated file starts from an empty config."); c = {}; }
}
if (c === null || typeof c !== "object" || Array.isArray(c)) c = {};
if (!c.$schema) c.$schema = "https://opencode.ai/config.json";

// Custom provider that speaks the Anthropic Messages API to the local router.
// The router adds the pod/OpenRouter credentials itself; this client key is a
// placeholder that is never forwarded to the pod or OpenRouter.
const providers = (c.providers && typeof c.providers === "object" && !Array.isArray(c.providers)) ? c.providers : {};
const models = {};
const addModel = (id, name) => { models[id] = { modelID: id, name }; };
addModel(e.POD_MODEL, "DeepSeek V4 Pro (pod)");
addModel("deepseek/deepseek-v4.1-flash", "DeepSeek Flash (OpenRouter)");
addModel("google/gemini-3.8-flash", "Gemini Flash (OpenRouter)");
addModel("google/gemini-4-hydrogen", "Gemini 4 Hydrogen (OpenRouter)");
addModel("google/gemini-4-neon", "Gemini 4 Neon (OpenRouter)");
addModel("google/gemini-4-carbon", "Gemini 4 Carbon (OpenRouter)");
providers[e.PROVIDER_ID] = {
  name: "claude-router",
  // The v2-native Anthropic-compatible runtime package: it sends the Messages
  // API shape the router (and Claude Code) speak. Do not use @ai-sdk/anthropic
  // here; v2.0.x had a custom-baseURL auth regression with it.
  package: "@opencode/ai/providers/anthropic-compatible",
  settings: { baseURL: e.BASE_URL + "/v1", apiKey: "claude-router" },
  models,
};
c.providers = providers;

// Default model, only when the user has not chosen one.
if (!c.model) c.model = e.DEFAULT_MODEL;

// Install the auto-approve plugin. opencode fetches Git/npm plugin specs on
// startup; having the entry here is the installation step.
const plugins = Array.isArray(c.plugins) ? c.plugins : [];
const has = plugins.some((p) => (typeof p === "string" ? p : p && p.package) === e.PLUGIN_REF);
if (!has) plugins.push(e.PLUGIN_REF);
c.plugins = plugins;

// Base permission policy: allow, so the classifier sees calls; .env still asks.
// An existing permissions list is kept, but auto mode only judges allow calls.
if (!Array.isArray(c.permissions)) {
  c.permissions = [
    { action: "*", resource: "*", effect: "allow" },
    { action: "read", resource: "*.env", effect: "ask" },
    { action: "read", resource: "*.env.*", effect: "ask" },
    { action: "read", resource: "*.env.example", effect: "allow" },
  ];
} else {
  say("keeping your existing permissions list; the auto-approve plugin only judges calls that resolve to allow.");
}

// Brave search MCP server on the pod (v2 shape: mcp.servers).
const mcp = (c.mcp && typeof c.mcp === "object" && !Array.isArray(c.mcp)) ? c.mcp : {};
if (mcp["brave-search"]) { delete mcp["brave-search"]; say("removed the OpenCode 1 style mcp.brave-search entry"); }
const servers = (mcp.servers && typeof mcp.servers === "object" && !Array.isArray(mcp.servers)) ? mcp.servers : {};
const braveUrl = e.POD_URL + "/brave/mcp";
const prev = servers["brave-search"];
if (prev && prev.url && prev.url !== braveUrl) say("replacing the existing brave-search server (" + prev.url + ") with " + braveUrl);
servers["brave-search"] = {
  type: "remote",
  url: braveUrl,
  oauth: false,
  headers: { Authorization: "Bearer " + e.POD_KEY },
};
mcp.servers = servers;
c.mcp = mcp;

process.stdout.write(JSON.stringify(c, null, 2) + "\n");
' > "$TMP/opencode.json"
install_file "$TMP/opencode.json" "$OC_CONFIG" 600

# ---------------------------------------------------------------------------
# 7. auto-approve classifier
# ---------------------------------------------------------------------------

step "Auto-approve: $OC_DIR/auto-approve.json"
info "Classifier (stage 1): $JUDGE_MODEL_ID"
info "Classifier (stage 2): $JUDGE2_MODEL_ID"
EXISTING="$OC_DIR/auto-approve.json" JUDGE_ID="$JUDGE_MODEL_ID" JUDGE2_ID="$JUDGE2_MODEL_ID" node -e '
const fs = require("fs");
const e = process.env;
const say = (m) => console.error("    ! " + m);
let c = {};
if (fs.existsSync(e.EXISTING)) {
  try { c = JSON.parse(fs.readFileSync(e.EXISTING, "utf8")); }
  catch { say(e.EXISTING + " is not valid JSON; the generated file starts from scratch."); c = {}; }
}
if (c === null || typeof c !== "object" || Array.isArray(c)) c = {};

c.enabled = true;
c.judge ??= { providerID: "claude-router", id: e.JUDGE_ID };
c.judge2 ??= { providerID: "claude-router", id: e.JUDGE2_ID };
c.twoStage ??= true;
c.subagents ??= "classify";          // judge subagent sessions too
c.escalate ??= { consecutive: 3, total: 20 };
c.userMessages ??= 6;
c.timeoutMs ??= 45000;
if (!Array.isArray(c.environment) || c.environment.length === 0) {
  c.environment = [
    "The working directory and its git repository are trusted.",
    "The claude-router at http://127.0.0.1:8787 is a local service owned by the user, and the RunPod pod and OpenRouter behind it are owned by the user.",
  ];
}
if (!Array.isArray(c.rules)) {
  c.rules = [
    "Building, testing, linting, formatting, installing project dependencies, and committing to a feature branch are routine work.",
  ];
}
process.stdout.write(JSON.stringify(c, null, 2) + "\n");
' > "$TMP/auto-approve.json"
install_file "$TMP/auto-approve.json" "$OC_DIR/auto-approve.json" 600

# Optional: mirror the classifier's decisions to a file. The plugin reads
# AUTO_APPROVE_LOG from the server's environment, so this sets it on the shared
# background service (one restart) rather than in the current shell.
if [[ -n ${AUTO_APPROVE_LOG:-} ]]; then
  if [[ "$("$OC_BIN" service get env AUTO_APPROVE_LOG 2>/dev/null || true)" == "$AUTO_APPROVE_LOG" ]]; then
    info "Decision log already set: $AUTO_APPROVE_LOG"
  elif "$OC_BIN" service set env AUTO_APPROVE_LOG "$AUTO_APPROVE_LOG" >/dev/null 2>&1; then
    ok "Decision log: $AUTO_APPROVE_LOG (server restarted to pick it up)"
  else
    warn "Could not set AUTO_APPROVE_LOG on the shared server. Run this as your user:"
    info "  opencode service set env AUTO_APPROVE_LOG $AUTO_APPROVE_LOG"
  fi
fi

# ---------------------------------------------------------------------------
# 8. Subagents on the pod (only with SUBAGENTS_ON_POD=1)
# ---------------------------------------------------------------------------

step "Subagents"
if [[ $SUBAGENTS_ON_POD == 1 ]]; then
  info "SUBAGENTS_ON_POD=1: subagents run on the pod ($POD_MODEL)."
  cat > "$TMP/Explore.md" <<EOF
---
description: Read-only search agent for broad fan-out searches across the codebase.
mode: subagent
model: $PROVIDER_ID/$POD_MODEL
---

You are a read-only search agent. Locate the relevant files and report paths with
short excerpts. Do not modify anything.
EOF
  install_file "$TMP/Explore.md" "$OC_DIR/agents/Explore.md" 644

  cat > "$TMP/test-runner.md" <<EOF
---
description: Runs the test suite and reports which tests fail, with the relevant output.
mode: subagent
model: $PROVIDER_ID/$POD_MODEL
---

Run the tests, then report failures with the smallest useful excerpt of output.
EOF
  install_file "$TMP/test-runner.md" "$OC_DIR/agents/test-runner.md" 644
else
  info "Skipped: subagents follow the model you pick."
  info "To run them on the flat-rate pod instead, rerun with SUBAGENTS_ON_POD=1."
  for f in "$OC_DIR/agents/Explore.md" "$OC_DIR/agents/test-runner.md"; do
    if [[ -f $f ]] && grep -q "^model: $PROVIDER_ID/$POD_MODEL\$" "$f"; then
      info "Note: $f still pins that agent to the pod (model: $PROVIDER_ID/$POD_MODEL)."
      info "      Delete it, or change its model: line, if that agent should not use the pod."
    fi
  done
fi

# ---------------------------------------------------------------------------
# 9. Optional end-to-end test
# ---------------------------------------------------------------------------

step "End-to-end test"
info "This sends one short prompt to each route through opencode. The OpenRouter"
info "ones cost a fraction of a cent."
if [[ -f $OC_CONFIG.new ]]; then
  info "($OC_CONFIG went to a .new file, so these use your current settings.)"
fi
if ask_yn "Run the test prompts now?" N; then
  for pair in \
    "$PROVIDER_ID/deepseek/deepseek-v4.1-flash:deepseek-ok" \
    "$PROVIDER_ID/google/gemini-3.8-flash:gemini-ok" \
    "$PROVIDER_ID/google/gemini-4-neon:neon-ok" \
    "$PROVIDER_ID/$POD_MODEL:pod-ok"; do
    model="${pair%:*}"; expect="${pair##*:}"
    reply="$("$OC_BIN" run --model "$model" "Reply with exactly: $expect" 2>&1 | tail -n 5 || true)"
    if [[ $reply == *"$expect"* ]]; then
      ok "$model -> $expect"
    else
      warn "$model did not reply '$expect'. Got: $(printf '%s' "$reply" | tr '\n' ' ' | cut -c1-200)"
    fi
  done
  info "Brave search:"
  reply="$("$OC_BIN" run --model "$PROVIDER_ID/$POD_MODEL" \
    "Use the brave_web_search tool to find today's top C++ news headline. Reply in one line." 2>&1 | tail -n 5 || true)"
  info "  $(printf '%s' "$reply" | tr '\n' ' ' | cut -c1-200)"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

step "Done"
if (( ${#CREATED[@]} ));     then info "Created:";     for f in "${CREATED[@]}";     do info "  $f"; done; fi
if (( ${#OVERWRITTEN[@]} )); then info "Overwrote (old copies saved as FILE.bak.$TS):"; for f in "${OVERWRITTEN[@]}"; do info "  $f"; done; fi
if (( ${#UNCHANGED[@]} ));   then info "Already up to date:"; for f in "${UNCHANGED[@]}"; do info "  $f"; done; fi

if (( ${#NEW_FILES[@]} )); then
  printf '\n    %sYou chose not to overwrite these files. Merge each .new file into the original yourself:%s\n' "$Y" "$N"
  for f in "${NEW_FILES[@]}"; do info "  $f.new  ->  $f"; done
  info "To compare them:  diff -u FILE FILE.new"
  info "After merging config.json, router.mjs or the service file, restart the router:"
  info "  ${RESTART_CMD:-node $ROUTER_DIR/router.mjs}"
fi

if (( ${#WARNINGS[@]} )); then
  printf '\n    %sWarnings:%s\n' "$Y" "$N"
  for w in "${WARNINGS[@]}"; do info "  - $w"; done
fi

if [[ $SUBAGENTS_ON_POD == 1 ]]; then
  SUBAGENT_NOTE="Subagents (Explore, test-runner) run on the pod."
else
  SUBAGENT_NOTE="Subagents follow the model you pick (SUBAGENTS_ON_POD=1 moves them to the pod)."
fi

cat <<EOF

    Next:
      1. Start opencode:  $OC_BIN
      2. Pick a model with /models. The router models appear as:
         claude-router/deepseek/deepseek-v4.1-flash  (default)
         claude-router/google/gemini-3.8-flash
         claude-router/$POD_MODEL
      3. Auto mode is on by default. /auto-approve shows its status and log;
         /auto-approve off turns it off for the session.
      4. $SUBAGENT_NOTE

    Config:       $OC_CONFIG
    Auto-approve: $OC_DIR/auto-approve.json
    Claude Code is untouched; ~/.claude and its setup script still work.
    Restart the router:  ${RESTART_CMD:-node $ROUTER_DIR/router.mjs}
    Router logs:         ${LOGS_CMD:-(run the router in a terminal)}
    OpenRouter spending: https://openrouter.ai/activity
EOF

# If the install dir was not on PATH when we started, a new terminal may not
# find the binary. Offer to persist it; stay quiet if it is already there.
if [[ -n ${BIN_DIR:-} && ":$PATH_AT_START:" != *":$BIN_DIR:"* ]]; then
  sh=${SHELL:-/bin/bash}
  case ${sh##*/} in
    zsh)  profile=$HOME/.zshrc;                   line="export PATH=\"$BIN_DIR:\$PATH\"" ;;
    fish) profile=$HOME/.config/fish/config.fish; line="fish_add_path \"$BIN_DIR\"" ;;
    bash) profile=$HOME/.bashrc;                  line="export PATH=\"$BIN_DIR:\$PATH\"" ;;
    *)    profile=$HOME/.profile;                 line="export PATH=\"$BIN_DIR:\$PATH\"" ;;
  esac
  if ! grep -Fq "$BIN_DIR" "$profile" 2>/dev/null; then
    printf '\n    %s!%s %s is not on PATH in a new terminal.\n' "$Y" "$N" "$BIN_DIR"
    if ask_yn "Add it to $profile now?" N; then
      mkdir -p "$(dirname "$profile")" 2>/dev/null || true
      printf '\n# added by %s\n%s\n' "$(basename "$0")" "$line" >>"$profile" \
        && info "Added to $profile. Open a new terminal to pick it up."
    else
      printf '    To fix it yourself, add this line to %s:\n\n        %s\n' "$profile" "$line"
    fi
  fi
fi
