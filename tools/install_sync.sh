#!/bin/bash
# Installs (or removes) the hourly Umbral Market sync as a macOS LaunchAgent.
#
#   tools/install_sync.sh                          # default: EU, PvE (set B), Alliance
#   tools/install_sync.sh --set A --faction horde  # any arguments are passed to umbral_sync.py
#   tools/install_sync.sh --uninstall
set -euo pipefail

LABEL="com.buyorder.umbralsync"
HERE="$(cd "$(dirname "$0")" && pwd)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/BuyOrderUmbralSync.log"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true

if [[ "${1:-}" == "--uninstall" ]]; then
  rm -f "$PLIST"
  echo "Removed $LABEL."
  exit 0
fi

EXTRA=""
for arg in "$@"; do
  EXTRA+=$'\n'"    <string>${arg}</string>"
done

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
python3 - "$HERE/com.buyorder.umbralsync.plist.template" "$PLIST" "$HERE/umbral_sync.py" "$LOG" "$EXTRA" <<'PY'
import sys
from xml.sax.saxutils import escape
template, out, script, log, extra = sys.argv[1:]
text = open(template).read()
text = text.replace("__SCRIPT_PATH__", escape(script)).replace("__LOG_PATH__", escape(log)).replace("__EXTRA_ARGS__", extra)
open(out, "w").write(text)
PY
plutil -lint "$PLIST" >/dev/null
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed $LABEL – syncs now and then every hour. Log: $LOG"
