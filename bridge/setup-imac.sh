#!/usr/bin/env bash
#
# One-shot setup for running Insaunity on an always-on Mac.
# NO admin / password: installs Node in user space, downloads the code (no git/
# Homebrew), builds the app + bridge, and runs it as a per-user launchd service
# (auto-start on boot, restart on crash), then publishes it on your Tailscale
# network — that's how your phone reaches it. (The bridge only listens on this Mac
# itself by default, so devices on the WiFi can NOT open it directly.)
# Safe to re-run (preserves your .env and saved data).
#
# It also installs an hourly AUTO-UPDATER (bridge/auto-update.sh): anything merged
# into GitHub `main` gets installed on this Mac automatically — no need to come back.
#
# How an install/update works (so a failure never leaves you with no app):
#   1. Build the new version in a side folder while the current one keeps running.
#   2. Stop the bridge, move the current version aside (…/custom-sauna-app.previous),
#      move the new one into place, start it.
#   3. If it doesn't answer within ~50s, put the previous version back.
#
# Run it with:
#   curl -fsSL https://raw.githubusercontent.com/tommyostendorf/custom-sauna-app/main/bridge/setup-imac.sh | bash
#
set -euo pipefail

REPO="tommyostendorf/custom-sauna-app"
DIR="$HOME/Projects/custom-sauna-app"
PREV="$DIR.previous"                 # the version before this install (kept for rollback)
STATE="$HOME/.local/insaunity"       # small state files that survive reinstalls
PORT=8787
BRANCH="${INSAUNITY_BRANCH:-main}"
AUTO="${INSAUNITY_AUTO_UPDATE:-0}"   # 1 when run by the hourly auto-updater
echo "=== Insaunity sauna bridge — Mac setup (no admin required) ==="

# --- Safety guard: never wipe a developer's working copy ---
# This script REPLACES $DIR. On the iMac that folder is a plain download
# (no .git). If it's a git checkout, this is a development machine — stop.
if [ -d "$DIR/.git" ]; then
  echo "!! $DIR is a git working copy (a development machine, not the iMac install)."
  echo "!! This installer would delete and replace it, so it's stopping here."
  echo "!! To develop, run the bridge with:  cd $DIR/bridge && npm run dev"
  exit 1
fi

# --- One install at a time (a manual run and the auto-updater must not overlap) ---
mkdir -p "$STATE" "$HOME/Projects"
LOCK="$STATE/install.lock"
# A lock older than an hour is left over from a crash — clear it.
if [ -d "$LOCK" ] && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then
  rmdir "$LOCK" 2>/dev/null || true
fi
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "!! Another install or update is already running. Try again in a few minutes."
  exit 1
fi
TMP=""
cleanup() { rmdir "$LOCK" 2>/dev/null || true; if [ -n "$TMP" ]; then rm -rf "$TMP"; fi; }
trap cleanup EXIT

# --- Node: use any existing install, else download official prebuilt binary ---
# (user-space, no admin, no git, no Xcode tools — the bridge has no native deps)
NODE_HOME="$HOME/.local/node"
for p in "$NODE_HOME/bin" /opt/homebrew/bin /usr/local/bin; do [ -x "$p/node" ] && export PATH="$p:$PATH"; done

if ! command -v node >/dev/null 2>&1; then
  echo ">> Downloading Node (prebuilt, user-space, no password)…"
  NODE_VERSION="v22.12.0"
  case "$(uname -m)" in arm64) NARCH=arm64;; *) NARCH=x64;; esac
  mkdir -p "$NODE_HOME"
  curl -fsSL "https://nodejs.org/dist/$NODE_VERSION/node-$NODE_VERSION-darwin-$NARCH.tar.gz" \
    | tar xz -C "$NODE_HOME" --strip-components=1
  export PATH="$NODE_HOME/bin:$PATH"
fi
echo ">> Node $(node -v), npm $(npm -v)"

# --- Which exact version? ---
# Ask GitHub for the branch's current commit ID ("SHA") so the auto-updater can tell
# later whether anything new has been merged. (The updater passes it in as INSAUNITY_REF.)
REF="${INSAUNITY_REF:-}"
if [ -z "$REF" ]; then
  REF="$(curl -fsSL -m 30 -H 'Accept: application/vnd.github.sha' \
    "https://api.github.com/repos/$REPO/commits/$BRANCH" 2>/dev/null || true)"
fi
[[ "$REF" =~ ^[0-9a-f]{40}$ ]] || REF=""   # anything odd: fall back to the branch tarball

# Called when this version can't be installed. The running version is left alone.
# For the auto-updater, remember the version so it isn't retried every hour.
give_up() {
  echo "!! $1"
  if [ "$AUTO" = "1" ] && [ -n "$REF" ]; then echo "$REF" > "$STATE/failed-sha"; fi
  exit 1
}

# --- Code: download + build in a side folder (the current app keeps running) ---
echo ">> Fetching app code (${REF:0:7}${REF:+ on }$BRANCH)…"
TMP="$(mktemp -d "$HOME/Projects/.insaunity-build.XXXXXX")"
curl -fsSL "https://github.com/$REPO/archive/${REF:-refs/heads/$BRANCH}.tar.gz" | tar xz -C "$TMP" \
  || give_up "Couldn't download the app code from GitHub."
NEW="$(find "$TMP" -maxdepth 1 -type d -name 'custom-sauna-app-*' | head -1)"
[ -n "$NEW" ] || give_up "The download didn't contain the app code."

echo ">> Building the app…"
( cd "$NEW/web" && npm install --no-fund --no-audit && NEXT_PUBLIC_BRIDGE_URL= npm run build ) \
  || give_up "Building the app failed. Nothing was changed — the current version is still running."
echo ">> Building the bridge…"
( cd "$NEW/bridge" && npm install --no-fund --no-audit && npm run build ) \
  || give_up "Building the bridge failed. Nothing was changed — the current version is still running."

# --- launchd per-user service for the bridge (no sudo) ---
NODE_BIN="$(command -v node)"
PLIST="$HOME/Library/LaunchAgents/com.insaunity.bridge.plist"
mkdir -p "$HOME/Library/LaunchAgents"

# --- Swap: stop the bridge, carry over settings + data, move the new version in ---
echo ">> Switching to the new version…"
launchctl unload "$PLIST" 2>/dev/null || true
# Copied now (after the bridge stopped) so no last-second changes are lost.
[ -f "$DIR/bridge/.env" ] && cp "$DIR/bridge/.env" "$NEW/bridge/.env"
if [ -d "$DIR/bridge/data" ]; then rm -rf "$NEW/bridge/data"; cp -R "$DIR/bridge/data" "$NEW/bridge/data"; fi
rm -rf "$PREV"
[ -d "$DIR" ] && mv "$DIR" "$PREV"
mv "$NEW" "$DIR"

# --- .env (the bridge auto-finds the sauna if this IP is wrong) ---
cd "$DIR/bridge"
if [ ! -f .env ]; then
  printf 'SAUNA_HOST=192.168.86.220\nPORT=%s\nBRIDGE_TOKEN=\nALLOWED_ORIGINS=*\n' "$PORT" > .env
  echo ">> Wrote default .env"
fi

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.insaunity.bridge</string>
  <key>ProgramArguments</key><array>
    <string>$NODE_BIN</string><string>$DIR/bridge/dist/server.js</string>
  </array>
  <key>WorkingDirectory</key><string>$DIR/bridge</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DIR/bridge/bridge.log</string>
  <key>StandardErrorPath</key><string>$DIR/bridge/bridge.log</string>
</dict></plist>
EOF
launchctl load "$PLIST"
echo ">> Bridge service started (auto-starts on boot)."

# --- Is the new bridge answering? (up to ~50s) ---
bridge_health() {
  local h=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    h="$(curl -s -m 3 "http://localhost:$PORT/api/health" || true)"
    [ -n "$h" ] && break
    sleep 2
  done
  echo "$h"
}
HEALTH="$(bridge_health)"

# --- Didn't start? Put the previous version back. ---
if [ -z "$HEALTH" ] && [ -d "$PREV" ]; then
  echo "!! The new version didn't start — putting the previous version back."
  launchctl unload "$PLIST" 2>/dev/null || true
  rm -rf "$DIR.failed"
  mv "$DIR" "$DIR.failed"   # kept so its bridge.log can be inspected
  mv "$PREV" "$DIR"
  launchctl load "$PLIST"
  HEALTH="$(bridge_health)"
  if [ -n "$HEALTH" ]; then
    give_up "Rolled back: the previous version is running again. (Failed version's log: $DIR.failed/bridge/bridge.log)"
  fi
  give_up "Rolled back, but the bridge still isn't answering. Check:  tail -50 $DIR/bridge/bridge.log"
fi

# Success (or a first install that needs attention — reported below): remember the version.
if [ -n "$HEALTH" ] && [ -n "$REF" ]; then
  echo "$REF" > "$STATE/installed-sha"
  rm -f "$STATE/failed-sha"
fi

# --- Auto-updater: checks GitHub hourly and installs anything newly merged ---
# The script is copied out of $DIR (a reinstall replaces $DIR while it's running).
# Written to a temp file then renamed, so a running updater never reads a half-written file.
UPDATER="$STATE/auto-update.sh"
cp "$DIR/bridge/auto-update.sh" "$UPDATER.tmp" && chmod +x "$UPDATER.tmp" && mv "$UPDATER.tmp" "$UPDATER"
UPLIST="$HOME/Library/LaunchAgents/com.insaunity.updater.plist"
UPLOG="$HOME/Library/Logs/insaunity-update.log"
# Only a manual run (re)loads the updater service: when the updater itself is running
# this script, reloading its own service would kill it halfway through.
if [ "$AUTO" != "1" ]; then
  mkdir -p "$HOME/Library/Logs"
  cat > "$UPLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.insaunity.updater</string>
  <key>ProgramArguments</key><array>
    <string>/bin/bash</string><string>$UPDATER</string>
  </array>
  <key>StartInterval</key><integer>3600</integer>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$NODE_HOME/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StandardOutPath</key><string>$UPLOG</string>
  <key>StandardErrorPath</key><string>$UPLOG</string>
</dict></plist>
EOF
  launchctl unload "$UPLIST" 2>/dev/null || true
  launchctl load "$UPLIST"
fi

# The auto-updater doesn't need the Tailscale step or the summary — it's already
# set up, and nobody is watching. Report briefly and stop.
if [ "$AUTO" = "1" ]; then
  [ -n "$HEALTH" ] || give_up "Updated to ${REF:0:7}, but the bridge isn't answering. Check: $DIR/bridge/bridge.log"
  echo ">> Updated to ${REF:0:7}. Bridge is answering."
  exit 0
fi

# --- Tailscale publish (this is how your phone reaches the app) ---
TS="${INSAUNITY_TAILSCALE:-/Applications/Tailscale.app/Contents/MacOS/Tailscale}"  # override only used for testing
[ -x "$TS" ] || TS="$(command -v tailscale || true)"

# Run a command but give up after N seconds (macOS has no `timeout` command).
# The Tailscale CLI has been seen to hang occasionally.
with_timeout() { local secs="$1"; shift; perl -e 'alarm shift; exec @ARGV' "$secs" "$@"; }

# Ask Tailscale for this Mac's https://<name>.<tailnet>.ts.net address (empty if unknown).
tailscale_url() {
  with_timeout 15 "$TS" status --json 2>/dev/null | node -e '
    let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
      try { const n = JSON.parse(s).Self.DNSName.replace(/\.$/, ""); if (n) console.log("https://" + n); } catch {}
    });' || true
}

TS_URL=""
TS_PROBLEM=""
if [ -n "${TS:-}" ] && [ -x "$TS" ]; then
  echo ">> Publishing the app on your Tailscale network…"
  if SERVE_OUT="$(with_timeout 30 "$TS" serve --bg "$PORT" 2>&1)"; then
    TS_URL="$(tailscale_url)"
  else
    echo "$SERVE_OUT"
    if echo "$SERVE_OUT" | grep -qi "not enabled"; then
      ENABLE_LINK="$(echo "$SERVE_OUT" | grep -Eo 'https://login\.tailscale\.com[^[:space:]]*' | head -1 || true)"
      TS_PROBLEM="Tailscale's \"Serve\" feature is switched off for your account.
   1. Turn it on: ${ENABLE_LINK:-open the Tailscale admin console → DNS → enable HTTPS Certificates}
   2. Then run:   \"$TS\" serve --bg $PORT"
    else
      TS_PROBLEM="Tailscale couldn't publish the app (message above). Make sure Tailscale is
   running and signed in on this Mac, then run:   \"$TS\" serve --bg $PORT"
    fi
  fi
else
  TS_PROBLEM="Tailscale isn't installed on this Mac. Your phone reaches the app through
   Tailscale, so install it (tailscale.com/download), sign in, then re-run this installer."
fi

# Which network interface is the bridge bound to? (localhost unless .env says otherwise)
BIND_HOST="$(grep -E '^BIND_HOST=' .env 2>/dev/null | tail -1 | cut -d= -f2 | tr -d '[:space:]' || true)"
BIND_HOST="${BIND_HOST:-127.0.0.1}"

echo ""
echo "=== Done! ==="
if [ -z "$HEALTH" ]; then
  echo "Bridge:  NOT responding. Check the log:  tail -50 $DIR/bridge/bridge.log"
elif echo "$HEALTH" | grep -q '"connected":true'; then
  echo "Bridge:  running ✓"
  echo "Sauna:   connected ✓"
else
  echo "Bridge:  running ✓"
  echo "Sauna:   not connected yet — the bridge keeps searching the network for it (usually"
  echo "         under a minute). Check again with:  curl -s localhost:$PORT/api/health"
  echo "         If it never connects, make sure the sauna has power and its WiFi extender is on."
fi
echo "Updates: automatic ✓ — this Mac checks GitHub every hour and installs anything new"
echo "         (never while the sauna is on). Log:  $UPLOG"

echo ""
if [ -n "$TS_URL" ]; then
  echo "Open the app on your phone (Tailscale must be switched ON on the phone):"
  echo "    $TS_URL"
  echo "Then in Safari: Share → Add to Home Screen."
elif [ -n "$TS_PROBLEM" ]; then
  echo "!! Your phone can't reach the app yet:"
  echo "   $TS_PROBLEM"
else
  echo "Published on Tailscale. To see the app's address, run:  \"$TS\" serve status"
fi

if [ "$BIND_HOST" != "127.0.0.1" ] && [ "$BIND_HOST" != "localhost" ]; then
  echo ""
  echo "Also open on this WiFi (BIND_HOST=$BIND_HOST in .env):"
  echo "    http://$(hostname -s 2>/dev/null || hostname).local:$PORT"
fi
echo "(On this Mac itself: http://localhost:$PORT)"
