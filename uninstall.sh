#!/usr/bin/env bash
# =============================================================================
# uninstall.sh — remove bt-audio-guard
# -----------------------------------------------------------------------------
# Usage:
#   ./uninstall.sh [--name NAME] [--prefix DIR] [--purge] [--yes]
#
#   --name NAME    unit/env basename used at install time (default bt-audio-guard)
#   --prefix DIR   install root that was used at install time (default $HOME)
#   --purge        also delete the script, env file and state log
#   --yes          do not ask for confirmation
# =============================================================================
set -euo pipefail

NAME="bt-audio-guard"
PREFIX="$HOME"
PURGE=0
YES=0

while [ $# -gt 0 ]; do
  case "$1" in
    --name)   NAME="${2:-}"; shift 2 ;;
    --prefix) PREFIX="${2:-}"; shift 2 ;;
    --purge)  PURGE=1; shift ;;
    --yes|-y) YES=1; shift ;;
    -h|--help) cat <<'EOF'
Usage:
  ./uninstall.sh [--name NAME] [--prefix DIR] [--purge] [--yes]

  --name NAME    unit/env basename used at install time (default bt-audio-guard)
  --prefix DIR   install root that was used at install time (default $HOME)
  --purge        also delete the script, env file and state log
  --yes          do not ask for confirmation
EOF
      exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

TARGET_SCRIPT="$PREFIX/.local/bin/bt-audio-guard.sh"
ENV_DIR="$PREFIX/.config/bt-audio-guard"
ENV_FILE="$ENV_DIR/$NAME.env"
TARGET_UNIT="$PREFIX/.config/systemd/user/$NAME.service"
LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/bt-audio-guard.log"
LOCK_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/bt-audio-guard.lock"
if [ "$NAME" != "bt-audio-guard" ]; then
  LOG_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/bt-audio-guard-$NAME.log"
  LOCK_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/bt-audio-guard-$NAME.lock"
fi
MANAGE_SYSTEMD=0
[ "$PREFIX/.config/systemd/user" = "$HOME/.config/systemd/user" ] && MANAGE_SYSTEMD=1

if [ "$YES" -ne 1 ]; then
  if [ "$PURGE" -eq 1 ]; then
    read -r -p "Stop and remove $NAME, its config, log and lock (--purge)? [y/N] " ans
  else
    read -r -p "Stop and remove the $NAME service? [y/N] " ans
  fi
  case "$ans" in y|Y|yes|YES) ;; *) echo "aborted"; exit 0 ;; esac
fi

if [ "$MANAGE_SYSTEMD" -eq 1 ]; then
  echo "Stopping $NAME"
  systemctl --user disable --now "$NAME" 2>/dev/null || true
  if [ -f "$TARGET_UNIT" ]; then
    rm -f "$TARGET_UNIT"
    echo "removed $TARGET_UNIT"
  fi
  systemctl --user daemon-reload 2>/dev/null || true
  systemctl --user reset-failed "$NAME" 2>/dev/null || true
else
  echo "custom prefix: removing files only (systemd untouched)"
  [ -f "$TARGET_UNIT" ] && { rm -f "$TARGET_UNIT"; echo "removed $TARGET_UNIT"; } || true
fi

if [ "$PURGE" -eq 1 ]; then
  if [ -f "$TARGET_SCRIPT" ]; then rm -f "$TARGET_SCRIPT"; echo "removed $TARGET_SCRIPT"; fi
  if [ -f "$ENV_FILE" ]; then rm -f "$ENV_FILE"; echo "removed $ENV_FILE"; fi
  rmdir "$ENV_DIR" 2>/dev/null || true
  if [ -f "$LOG_FILE" ]; then rm -f "$LOG_FILE"; echo "removed $LOG_FILE"; fi
  if [ -f "$LOCK_FILE" ]; then rm -f "$LOCK_FILE"; echo "removed $LOCK_FILE"; fi
else
  echo "kept: $ENV_DIR, $TARGET_SCRIPT, $LOG_FILE  (use --purge to delete)"
fi

echo "✔ uninstalled $NAME"
