#!/usr/bin/env bash
#
# claude-code-setup.sh — set up Claude Code with the claude-router.
#
# Runs every step of:
#   docs/ARCHITECTING-AND-SUBAGENTS.md  (router, pod models, service, subagents, Brave MCP)
#   docs/openrouter.ai.md               (OpenRouter gateway and model rows)
#
# Usage:
#   bash docs/scripts/claude-code-setup.sh
#
# It asks for the pod URL, the pod API key and an OpenRouter key, then writes:
#   ~/.local/share/claude-router/router.mjs
#   ~/.local/share/claude-router/config.json
#   ~/.claude/settings.json
#   ~/.claude/agents/Explore.md       (only with SUBAGENTS_ON_POD=1)
#   ~/.claude/agents/test-runner.md   (only with SUBAGENTS_ON_POD=1)
#   ~/.config/systemd/user/claude-router.service             (Linux)
#   ~/Library/LaunchAgents/org.cppalliance.claude-router.plist (macOS)
# starts the router as a service, and registers the pod's Brave MCP server.
#
# A file that does not exist yet is created. A file that exists and differs asks
# first: overwrite it (the old one is kept as FILE.bak.<timestamp>), or write the
# new version to FILE.new and merge the two yourself. config.json and
# settings.json are built from your current file plus the additions, so other
# settings you already have are carried over.
#
# Safe to run again: it offers the values already in config.json as defaults,
# and files that would not change are left alone.
#
# PATH: if the install directory is not on PATH, the script offers (as its last
# step) to add it to your shell's startup file, or prints the line to add
# yourself. When it is already on PATH, nothing is printed.
#
# Subagents on the pod (off by default):
#   SUBAGENTS_ON_POD=1 bash docs/scripts/claude-code-setup.sh
# also sets CLAUDE_CODE_SUBAGENT_MODEL=deepseek-v4-pro and writes the Explore and
# test-runner agents pinned to the pod, so subagent work runs on the flat-rate pod
# instead of the model you picked in /model. That saves per-token spend, but makes
# the shared pod a single point of failure for every user's subagents. Without it,
# subagents follow your /model choice (e.g. OpenRouter).
#
# Sandbox (this -2 version; on by default, SANDBOX=0 to skip):
# also turns on Claude Code's sandbox in ~/.claude/settings.json, for every
# project and every model. Shell commands then run without a prompt inside an
# OS-enforced boundary: writes only to the project folder and temp, network only
# to the domains in SANDBOX_DOMAINS below (anything else asks). This is the
# replacement for auto mode on non-Claude models, whose built-in safety check
# ends by 2027-01-15. `git push` always asks. Pair it with acceptEdits mode
# (Shift+Tab in a session) so file edits don't prompt either.
# Linux needs bubblewrap and socat; macOS needs nothing extra (Seatbelt).
#
# Requires: bash, curl, Node.js 18+, Linux (systemd) or macOS.

set -euo pipefail

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

ROUTER_URL="https://raw.githubusercontent.com/cppalliance/runpod/master/docs/claude-router/router.mjs"
ROUTER_DIR="${CLAUDE_ROUTER_DIR:-$HOME/.local/share/claude-router}"
CLAUDE_DIR="$HOME/.claude"
POD_MODEL="deepseek-v4-pro"
SUBAGENTS_ON_POD="${SUBAGENTS_ON_POD:-0}"   # 1 = send subagents to the pod (see the top of this file)
SANDBOX="${SANDBOX:-1}"                     # 0 = leave the sandbox settings alone (see the top of this file)
# Hosts sandboxed commands may reach without asking. Every entry is a place data
# could be sent, so keep it short; added to (never removed from) your current list.
SANDBOX_DOMAINS="github.com codeload.github.com objects.githubusercontent.com pypi.org files.pythonhosted.org registry.npmjs.org"
MIN_NODE_MAJOR=18
MIN_CLAUDE_VERSION="2.1.281"   # modelPicker rows (openrouter.ai.md)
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

version_ge() { # version_ge 2.1.300 2.1.281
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

printf '%sClaude Code + claude-router setup%s\n' "$B" "$N"
info "Sets up the pod model, the OpenRouter models, the router service, subagents"
info "and Brave web search, as described in ARCHITECTING-AND-SUBAGENTS.md and"
info "openrouter.ai.md."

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
export PATH="$HOME/.local/bin:$PATH"   # where the Claude Code installer puts claude
if ! command -v claude >/dev/null; then
  warn "Claude Code is not installed."
  if ask_yn "Install it now with the official installer (curl -fsSL https://claude.ai/install.sh | bash)?" Y; then
    curl -fsSL https://claude.ai/install.sh | bash
    hash -r
    command -v claude >/dev/null || die "Claude Code installed, but 'claude' is not on PATH. Open a new terminal and run this script again."
  else
    die "Claude Code is required. Install it and run this script again."
  fi
fi
CLAUDE_BIN="$(command -v claude)"
BIN_DIR="$(dirname "$CLAUDE_BIN")"
CLAUDE_VERSION="$(claude --version 2>/dev/null | awk '{print $1}')"
if version_ge "$CLAUDE_VERSION" "$MIN_CLAUDE_VERSION"; then
  ok "Claude Code $CLAUDE_VERSION"
else
  warn "Claude Code $CLAUDE_VERSION is older than $MIN_CLAUDE_VERSION; the OpenRouter rows in /model need $MIN_CLAUDE_VERSION."
  if ask_yn "Run 'claude update' now?" Y; then
    claude update || warn "'claude update' failed; update Claude Code yourself."
    CLAUDE_VERSION="$(claude --version 2>/dev/null | awk '{print $1}')"
    info "Claude Code is now $CLAUDE_VERSION"
  fi
fi

if [[ $SANDBOX == 1 ]]; then
  if [[ $OS == Darwin ]]; then
    ok "Sandbox: macOS uses the built-in Seatbelt framework, nothing to install"
  else
    MISSING=()
    command -v bwrap >/dev/null || MISSING+=(bubblewrap)
    command -v socat >/dev/null || MISSING+=(socat)
    if (( ${#MISSING[@]} )); then
      # The package names are the same on all four package managers.
      INSTALL_CMD=""
      if   command -v apt-get >/dev/null; then INSTALL_CMD="sudo apt-get install -y ${MISSING[*]}"
      elif command -v dnf     >/dev/null; then INSTALL_CMD="sudo dnf install -y ${MISSING[*]}"
      elif command -v pacman  >/dev/null; then INSTALL_CMD="sudo pacman -S --needed --noconfirm ${MISSING[*]}"
      elif command -v zypper  >/dev/null; then INSTALL_CMD="sudo zypper install -y ${MISSING[*]}"
      fi
      info "The sandbox needs ${MISSING[*]}; without it Claude Code runs commands unsandboxed."
      if [[ -n $INSTALL_CMD ]] && ask_yn "Install now ($INSTALL_CMD)? It asks for your sudo password." Y; then
        if $INSTALL_CMD </dev/tty && command -v bwrap >/dev/null && command -v socat >/dev/null; then
          ok "Sandbox: installed ${MISSING[*]}"
        else
          warn "Installing ${MISSING[*]} failed. Install them yourself, then restart Claude Code."
        fi
      else
        warn "The sandbox stays off until you install ${MISSING[*]}${INSTALL_CMD:+ ($INSTALL_CMD)} and restart Claude Code."
      fi
    else
      ok "Sandbox: bubblewrap and socat found"
    fi
  fi
fi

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
# 6. ~/.claude/settings.json
# ---------------------------------------------------------------------------

step "Claude Code settings: $CLAUDE_DIR/settings.json"
EXISTING="$CLAUDE_DIR/settings.json" BASE_URL="$BASE_URL" POD_MODEL="$POD_MODEL" SUBAGENTS_ON_POD="$SUBAGENTS_ON_POD" \
  SANDBOX="$SANDBOX" SANDBOX_DOMAINS="$SANDBOX_DOMAINS" node -e '
const fs = require("fs");
const e = process.env;
const say = (m) => console.error("    ! " + m);
let s = {};
if (fs.existsSync(e.EXISTING)) {
  try { s = JSON.parse(fs.readFileSync(e.EXISTING, "utf8")); }
  catch { say(e.EXISTING + " is not valid JSON; the new version starts from scratch."); s = {}; }
}
if (s === null || typeof s !== "object" || Array.isArray(s)) s = {};

// env: point Claude Code at the router.
const env = (s.env && typeof s.env === "object" && !Array.isArray(s.env)) ? s.env : {};
env.ANTHROPIC_BASE_URL = e.BASE_URL;
// Auto mode: the pod cannot run the Anthropic server-side safety check, so have
// Claude Code run its own (ARCHITECTING-AND-SUBAGENTS.md, step 4), on Claude
// Haiku via OpenRouter: a Claude model judging the actions, and a pool no one
// uses for their main model, so it keeps working when the Claude allowance runs
// out (openrouter.ai.md).
env.CLAUDE_CODE_AUTO_MODE_SERVER = "0";
env.CLAUDE_CODE_AUTO_MODE_MODEL = "anthropic/claude-haiku-5-5";
// Subagents on the pod only when asked for (SUBAGENTS_ON_POD=1). Otherwise drop
// the pod value an earlier run of this script set, so subagents follow /model;
// any other value was set on purpose and stays.
if (e.SUBAGENTS_ON_POD === "1") {
  env.CLAUDE_CODE_SUBAGENT_MODEL = e.POD_MODEL;
} else if (env.CLAUDE_CODE_SUBAGENT_MODEL === e.POD_MODEL) {
  delete env.CLAUDE_CODE_SUBAGENT_MODEL;
  console.error("    Removing CLAUDE_CODE_SUBAGENT_MODEL=" + e.POD_MODEL + " so subagents follow your /model choice.");
  console.error("    (Run with SUBAGENTS_ON_POD=1 to keep subagents on the pod.)");
}
// Replaced by the pod row in modelPicker (openrouter.ai.md, step 3).
for (const k of ["ANTHROPIC_CUSTOM_MODEL_OPTION", "ANTHROPIC_CUSTOM_MODEL_OPTION_NAME",
                 "ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION"]) delete env[k];
s.env = env;

for (const k of ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"])
  if (k in env) say("settings.json sets env." + k + ": it overrides your Claude subscription for every model. ARCHITECTING-AND-SUBAGENTS.md says to remove it.");
for (const k of ["ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL"])
  if (k in env) say("settings.json sets env." + k + ", which pins a Claude alias to another model. ARCHITECTING-AND-SUBAGENTS.md says to leave it unset.");
const deny = s.permissions && Array.isArray(s.permissions.deny) ? s.permissions.deny : [];
if (deny.includes("WebSearch"))
  say("settings.json denies WebSearch globally; with the router WebSearch still works on the Claude models. Consider removing that rule.");

// modelPicker rows (openrouter.ai.md, step 3).
const rows = [
  { model: "deepseek/deepseek-v4.1-flash[1m]", label: "DeepSeek Flash (OpenRouter)",
    description: "deepseek/deepseek-v4.1-flash, billed to OpenRouter credits", behavesAs: "claude-sonnet-4-6" },
  { model: "google/gemini-3.8-flash[1m]", label: "Gemini Flash (OpenRouter)",
    description: "google/gemini-3.8-flash, billed to OpenRouter credits", behavesAs: "claude-sonnet-4-6" },
  { model: "google/gemini-4-hydrogen[1m]", label: "Gemini 4 Hydrogen (OpenRouter)",
    description: "google/gemini-4-hydrogen, billed to OpenRouter credits", behavesAs: "claude-sonnet-4-6" },
  { model: "google/gemini-4-neon[1m]", label: "Gemini 4 Neon (OpenRouter)",
    description: "google/gemini-4-neon, billed to OpenRouter credits", behavesAs: "claude-sonnet-4-6" },
  { model: "google/gemini-4-carbon[1m]", label: "Gemini 4 Carbon (OpenRouter)",
    description: "google/gemini-4-carbon, billed to OpenRouter credits", behavesAs: "claude-opus-4-8" },
  { model: e.POD_MODEL, label: "DeepSeek V4 Pro (pod)",
    description: "Self-hosted DeepSeek V4 Pro", behavesAs: "claude-opus-4-8" },
];
const base = (m) => String(m || "").replace(/\[[^\]]*\]$/, "");
const mp = (s.modelPicker && typeof s.modelPicker === "object" && !Array.isArray(s.modelPicker)) ? s.modelPicker : {};
const options = Array.isArray(mp.options) ? mp.options : [];
for (const row of rows) {
  const i = options.findIndex((o) => o && base(o.model) === base(row.model));
  if (i >= 0) options[i] = row; else options.push(row);
}
mp.options = options;
s.modelPicker = mp;

// Sandbox (see the top of this file). Merged into what is there: existing
// domains and rules stay, ours are added once.
if (e.SANDBOX === "1") {
  const obj = (v) => (v && typeof v === "object" && !Array.isArray(v)) ? v : {};
  const sb = obj(s.sandbox);
  sb.enabled = true;
  sb.autoAllowBashIfSandboxed = true;   // sandboxed commands run without a prompt
  const net = obj(sb.network);
  const domains = Array.isArray(net.allowedDomains) ? net.allowedDomains : [];
  for (const d of e.SANDBOX_DOMAINS.split(/\s+/).filter(Boolean))
    if (!domains.includes(d)) domains.push(d);
  net.allowedDomains = domains;
  sb.network = net;
  s.sandbox = sb;

  // github.com is allowed, so a push would otherwise go through unasked.
  const perms = obj(s.permissions);
  const askRules = Array.isArray(perms.ask) ? perms.ask : [];
  if (!askRules.includes("Bash(git push *)")) askRules.push("Bash(git push *)");
  perms.ask = askRules;
  s.permissions = perms;
}

process.stdout.write(JSON.stringify(s, null, 2) + "\n");
' > "$TMP/settings.json"
install_file "$TMP/settings.json" "$CLAUDE_DIR/settings.json" 600

# ---------------------------------------------------------------------------
# 7. Subagents on the pod (only with SUBAGENTS_ON_POD=1)
# ---------------------------------------------------------------------------

step "Subagents"
if [[ $SUBAGENTS_ON_POD == 1 ]]; then
info "SUBAGENTS_ON_POD=1: subagents run on the pod ($POD_MODEL)."
cat > "$TMP/Explore.md" <<EOF
---
name: Explore
description: Read-only search agent for broad fan-out searches across the codebase.
model: $POD_MODEL
tools: Read, Grep, Glob, Bash
---

You are a read-only search agent. Locate the relevant files and report paths with
short excerpts. Do not modify anything.
EOF
install_file "$TMP/Explore.md" "$CLAUDE_DIR/agents/Explore.md" 644

cat > "$TMP/test-runner.md" <<EOF
---
name: test-runner
description: Runs the test suite and reports which tests fail, with the relevant output.
model: $POD_MODEL
tools: Bash, Read, Grep
---

Run the tests, then report failures with the smallest useful excerpt of output.
EOF
install_file "$TMP/test-runner.md" "$CLAUDE_DIR/agents/test-runner.md" 644
else
  info "Skipped: subagents follow the model you pick in /model."
  info "To run them on the flat-rate pod instead, rerun with SUBAGENTS_ON_POD=1."
  for f in "$CLAUDE_DIR/agents/Explore.md" "$CLAUDE_DIR/agents/test-runner.md"; do
    if [[ -f $f ]] && grep -q "^model: $POD_MODEL\$" "$f"; then
      info "Note: $f still pins that agent to the pod (model: $POD_MODEL)."
      info "      Delete it, or change its model: line, if that agent should not use the pod."
    fi
  done
fi

# ---------------------------------------------------------------------------
# 8. Brave web search (MCP server on the pod)
# ---------------------------------------------------------------------------

step "Brave web search MCP server"
info "Built-in WebSearch only works on the Claude models. The pod runs a Brave"
info "search MCP server that works on every model."
ADD_BRAVE=1
if claude mcp get brave-search >/dev/null 2>&1; then
  info "An MCP server named brave-search is already configured:"
  claude mcp get brave-search 2>/dev/null | sed 's/^/      /' | grep -v -i 'authorization' || true
  if ask_yn "Replace it with the pod's Brave server ($POD_URL/brave/mcp)?" Y; then
    claude mcp remove brave-search --scope user >/dev/null 2>&1 || true
    if claude mcp get brave-search >/dev/null 2>&1; then
      warn "brave-search is also defined in another scope (project or local); remove it there with 'claude mcp remove brave-search'."
      ADD_BRAVE=0
    fi
  else
    ADD_BRAVE=0
    info "Left brave-search as it is."
  fi
fi
if (( ADD_BRAVE )); then
  if claude mcp add brave-search "$POD_URL/brave/mcp" --transport http --scope user \
       --header "Authorization: Bearer $POD_KEY" >/dev/null; then
    ok "Added brave-search (user scope) -> $POD_URL/brave/mcp"
  else
    warn "claude mcp add brave-search failed."
  fi
fi

# ---------------------------------------------------------------------------
# 9. Optional end-to-end test
# ---------------------------------------------------------------------------

step "End-to-end test"
info "This sends one short prompt to each route: the OpenRouter models, the pod,"
info "and Claude Sonnet on your own account. The OpenRouter ones cost a fraction of"
info "a cent; the last one counts against your Claude plan."
if [[ -f $CLAUDE_DIR/settings.json.new ]]; then
  info "(settings.json went to a .new file, so these use your current settings.)"
fi
if ask_yn "Run the test prompts now?" N; then
  for pair in "deepseek/deepseek-v4.1-flash:deepseek-ok" "google/gemini-3.8-flash:gemini-ok" \
              "google/gemini-4-hydrogen:hydrogen-ok" "google/gemini-4-neon:neon-ok" \
              "google/gemini-4-carbon:carbon-ok" \
              "$POD_MODEL:pod-ok" "sonnet:anthropic-ok"; do
    model="${pair%:*}"; expect="${pair##*:}"
    reply="$(claude -p "Reply with exactly: $expect" --model "$model" 2>&1 | tail -n 3 || true)"
    if [[ $reply == *"$expect"* ]]; then
      ok "$model -> $expect"
    else
      warn "$model did not reply '$expect'. Got: $(printf '%s' "$reply" | tr '\n' ' ' | cut -c1-200)"
    fi
  done
  info "Brave search:"
  reply="$(claude -p "Use the brave_web_search tool to find today's top C++ news headline. Reply in one line." 2>&1 | tail -n 3 || true)"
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
  SUBAGENT_NOTE="Subagents (CLAUDE_CODE_SUBAGENT_MODEL, Explore, test-runner) run on the pod."
else
  SUBAGENT_NOTE="Subagents follow your /model choice (SUBAGENTS_ON_POD=1 moves them to the pod)."
fi

cat <<EOF

    Next:
      1. Restart Claude Code (quit every running session and start it again).
      2. Run /model and pick a model: the OpenRouter ones, the pod, or one of
         the Claude models.
      3. $SUBAGENT_NOTE
      4. Sandbox: in a session, type /sandbox and check the Config tab. With a
         non-Claude model, press Shift+Tab until it says "accept edits on".
         Test: ask Claude to run the build (no prompt), then to run
         'curl https://example.com' (should ask), then 'git push' (should ask).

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
