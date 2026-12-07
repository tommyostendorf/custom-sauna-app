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
# Run it with:
#   curl -fsSL https://raw.githubusercontent.com/tommyostendorf/custom-sauna-app/main/bridge/setup-imac.sh | bash
#
set -euo pipefail

DIR="$HOME/Projects/custom-sauna-app"
PORT=8787
BRANCH="${INSAUNITY_BRANCH:-main}"
echo "=== Insaunity sauna bridge — Mac setup (no admin required) ==="

# --- Safety guard: never wipe a developer's working copy ---
# This script DELETES and replaces $DIR. On the iMac that folder is a plain download
# (no .git). If it's a git checkout, this is a development machine — stop.
if [ -d "$DIR/.git" ]; then
  echo "!! $DIR is a git working copy (a development machine, not the iMac install)."
  echo "!! This installer would delete and replace it, so it's stopping here."
  echo "!! To develop, run the bridge with:  cd $DIR/bridge && npm run dev"
  exit 1
fi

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

# --- Code: download tarball (no git, no admin) ---
echo ">> Fetching app code ($BRANCH)…"
mkdir -p "$HOME/Projects"
TMP="$(mktemp -d)"
curl -fsSL "https://github.com/tommyostendorf/custom-sauna-app/archive/refs/heads/$BRANCH.tar.gz" | tar xz -C "$TMP"
EXTRACTED="$(find "$TMP" -maxdepth 1 -type d -name 'custom-sauna-app-*' | head -1)"
# preserve existing config + data across re-runs
[ -f "$DIR/bridge/.env" ] && cp "$DIR/bridge/.env" "$TMP/keep.env"
[ -d "$DIR/bridge/data" ] && cp -R "$DIR/bridge/data" "$TMP/keep-data"
rm -rf "$DIR"
mv "$EXTRACTED" "$DIR"
[ -f "$TMP/keep.env" ] && mv "$TMP/keep.env" "$DIR/bridge/.env"
[ -d "$TMP/keep-data" ] && mv "$TMP/keep-data" "$DIR/bridge/data"
rm -rf "$TMP"

# --- Build the app (static export) so the bridge can serve it locally ---
echo ">> Building the app…"
( cd "$DIR/web" && npm install --no-fund --no-audit && NEXT_PUBLIC_BRIDGE_URL= npm run build )

# --- Build bridge ---
cd "$DIR/bridge"
echo ">> Installing dependencies…"; npm install --no-fund --no-audit
echo ">> Building…"; npm run build

# --- .env (the bridge auto-finds the sauna if this IP is wrong) ---
if [ ! -f .env ]; then
  printf 'SAUNA_HOST=192.168.86.216\nPORT=%s\nBRIDGE_TOKEN=\nALLOWED_ORIGINS=*\n' "$PORT" > .env
  echo ">> Wrote default .env"
fi

# --- launchd per-user service (no sudo) ---
NODE_BIN="$(command -v node)"
PLIST="$HOME/Library/LaunchAgents/com.insaunity.bridge.plist"
mkdir -p "$HOME/Library/LaunchAgents"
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
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo ">> Bridge service installed and started (auto-starts on boot)."
sleep 3

# --- Tailscale publish (this is how your phone reaches the app) ---
TS="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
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
  if SERVE_OUT="$("$TS" serve --bg "$PORT" 2>&1)"; then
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

# --- Final check: is the bridge up, and is it talking to the sauna? ---
# Give the service a few seconds to start, then ask its health endpoint.
HEALTH=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  HEALTH="$(curl -s -m 3 "http://localhost:$PORT/api/health" || true)"
  [ -n "$HEALTH" ] && break
  sleep 2
done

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
