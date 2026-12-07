#!/bin/bash
#
# Insaunity auto-updater. launchd runs this every hour on the iMac
# (service "com.insaunity.updater", installed by setup-imac.sh).
#
# What it does: asks GitHub for the newest version of the `main` branch. If that's
# newer than what's installed, it re-runs the installer with that exact version.
# The installer builds the new version alongside the running one, swaps it in,
# and rolls back automatically if the new version doesn't start.
#
# It skips the update (and tries again next hour) if:
#   - GitHub can't be reached
#   - the sauna is ON (never restart the app mid-session)
#   - that exact version already failed to install (waits for a newer merge)
#
# This file is copied to ~/.local/insaunity/ so a reinstall can't delete it mid-run.
# Log: ~/Library/Logs/insaunity-update.log
# Turn auto-updates off:  launchctl unload ~/Library/LaunchAgents/com.insaunity.updater.plist
#
set -uo pipefail

REPO="tommyostendorf/custom-sauna-app"
STATE="$HOME/.local/insaunity"   # remembers which version is installed / failed
LOG="$HOME/Library/Logs/insaunity-update.log"
PORT=8787

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# Keep the log from growing forever (trim to the last 2000 lines past ~1 MB).
if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 1000000 ]; then
  tail -n 2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi

# 1. What's the newest version on GitHub? (a 40-character commit ID, the "SHA")
LATEST="$(curl -fsSL -m 30 -H 'Accept: application/vnd.github.sha' \
  "https://api.github.com/repos/$REPO/commits/main" 2>/dev/null)" || {
  log "Couldn't reach GitHub — will try again next hour."; exit 0; }
if ! [[ "$LATEST" =~ ^[0-9a-f]{40}$ ]]; then
  log "Unexpected answer from GitHub — will try again next hour."; exit 0
fi

# 2. Already have it? Stay quiet (this is the normal case, every hour).
INSTALLED="$(cat "$STATE/installed-sha" 2>/dev/null || true)"
[ "$LATEST" = "$INSTALLED" ] && exit 0

# 3. This exact version already failed to install? Wait for a newer one.
[ "$LATEST" = "$(cat "$STATE/failed-sha" 2>/dev/null || true)" ] && exit 0

# 4. Never restart the app while the sauna is running.
if curl -s -m 5 "http://localhost:$PORT/api/status" | grep -q '"power":true'; then
  log "New version ${LATEST:0:7} is ready, but the sauna is on — will try again next hour."
  exit 0
fi

# 5. Download that exact version's installer in full, then run it.
log "New version ${LATEST:0:7} found (installed: ${INSTALLED:0:7}) — updating…"
SCRIPT="$(curl -fsSL -m 60 "https://raw.githubusercontent.com/$REPO/$LATEST/bridge/setup-imac.sh")" || {
  log "Couldn't download the installer — will try again next hour."; exit 0; }

if INSAUNITY_AUTO_UPDATE=1 INSAUNITY_REF="$LATEST" bash -c "$SCRIPT"; then
  log "Update to ${LATEST:0:7} finished."
else
  log "Update to ${LATEST:0:7} FAILED — the previous version is still running."
fi
