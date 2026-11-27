#!/usr/bin/env bash
# =============================================================================
# install.sh — install bt-audio-guard as a systemd --user service
# -----------------------------------------------------------------------------
# Usage:
#   ./install.sh --mac AA:BB:CC:DD:EE:FF [options]
#
# Options:
#   --mac MAC           headset MAC to protect (required)
#   --name NAME         unit/env basename            (default bt-audio-guard)
#   --interval N        poll interval seconds        (default 15)
#   --lookback N        fault window seconds         (default 90)
#   --strikes N         consecutive hits required    (default 2)
#   --cooldown N        min seconds between heals    (default 300)
#   --dry-run           install in observe-only mode (BT_GUARD_DRY_RUN=1)
#   --no-start          install + enable, do not start now
#   --prefix DIR        install root (default $HOME)
#   --list-devices      print paired bluetooth devices and exit
#   --force             overwrite existing install without asking
#   -h, --help          this help
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_SCRIPT="$REPO_DIR/bin/bt-audio-guard.sh"
SRC_UNIT="$REPO_DIR/systemd/bt-audio-guard.service"

MAC=""
NAME="bt-audio-guard"
INTERVAL=15
LOOKBACK=90
STRIKES=2
COOLDOWN=300
DRY_RUN=0
NO_START=0
PREFIX="$HOME"
FORCE=0

die()  { printf 'error: %s\n' "$*" >&2; exit 2; }
note() { printf '  %s\n' "$*"; }

usage() {
  cat <<'EOF'
Usage:
  ./install.sh --mac AA:BB:CC:DD:EE:FF [options]

Options:
  --mac MAC           headset MAC to protect (required)
  --name NAME         unit/env basename            (default bt-audio-guard)
  --interval N        poll interval seconds        (default 15)
  --lookback N        fault window seconds         (default 90)
  --strikes N         consecutive hits required    (default 2)
  --cooldown N        min seconds between heals    (default 300)
  --dry-run           install in observe-only mode (BT_GUARD_DRY_RUN=1)
  --no-start          install + enable, do not start now
  --prefix DIR        install root (default $HOME)
  --list-devices      print paired bluetooth devices and exit
  --force             overwrite existing install without asking
  -h, --help          this help
EOF
}

list_devices() {
  command -v bluetoothctl >/dev/null || die "bluetoothctl not found (install bluez)"
  printf '%-20s %s\n' "MAC" "NAME"
  while read -r _ mac name; do
    [ -n "${mac:-}" ] || continue
    icon=$(bluetoothctl info "$mac" 2>/dev/null | awk -F': ' '/Icon:/{print $2}')
    case "$icon" in
      audio-*) printf '%-20s %s  [%s]\n' "$mac" "$name" "$icon" ;;
      *)       printf '%-20s %s  (%s)\n'  "$mac" "$name" "${icon:-unknown}" ;;
    esac
  done < <(bluetoothctl devices 2>/dev/null)
}

while [ $# -gt 0 ]; do
  case "$1" in
    --mac)          MAC="${2:-}"; shift 2 ;;
    --name)         NAME="${2:-}"; shift 2 ;;
    --interval)     INTERVAL="${2:-}"; shift 2 ;;
    --lookback)     LOOKBACK="${2:-}"; shift 2 ;;
    --strikes)      STRIKES="${2:-}"; shift 2 ;;
    --cooldown)     COOLDOWN="${2:-}"; shift 2 ;;
    --dry-run)      DRY_RUN=1; shift ;;
    --no-start)     NO_START=1; shift ;;
    --prefix)       PREFIX="${2:-}"; shift 2 ;;
    --list-devices) list_devices; exit 0 ;;
    --force)        FORCE=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

# ---------- preconditions ----------
command -v bluetoothctl >/dev/null || die "bluetoothctl not found (install bluez)"
command -v journalctl   >/dev/null || die "journalctl not found (systemd required)"
command -v systemctl    >/dev/null || die "systemctl not found"
[ -f "$SRC_SCRIPT" ] || die "missing $SRC_SCRIPT (run from the repo root)"
[ -f "$SRC_UNIT" ]   || die "missing $SRC_UNIT"

[[ "$NAME" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid --name: $NAME"
MAC="${MAC^^}"
if [ -z "$MAC" ]; then
  echo "A headset MAC is required. Paired devices:"
  list_devices
  die "re-run with --mac AA:BB:CC:DD:EE:FF"
fi
[[ "$MAC" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]] || die "invalid MAC: $MAC"

if ! bluetoothctl info "$MAC" 2>/dev/null | grep -q 'Paired: yes'; then
  printf 'warning: %s is not currently paired — did you pick the right MAC?\n' "$MAC" >&2
  if [ "$FORCE" -ne 1 ]; then
    die "refusing to install for an unpaired device (use --force to override)"
  fi
fi

BIN_DIR="$PREFIX/.local/bin"
CONF_DIR="$PREFIX/.config/bt-audio-guard"
UNIT_DIR="$PREFIX/.config/systemd/user"
TARGET_SCRIPT="$BIN_DIR/bt-audio-guard.sh"
TARGET_UNIT="$UNIT_DIR/$NAME.service"
ENV_FILE="$CONF_DIR/$NAME.env"
MANAGE_SYSTEMD=0
[ "$UNIT_DIR" = "$HOME/.config/systemd/user" ] && MANAGE_SYSTEMD=1

# Per-instance log/lock so a second --name can run alongside the first.
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
if [ "$NAME" = "bt-audio-guard" ]; then
  LOG_PATH="$STATE_DIR/bt-audio-guard.log"
  LOCK_PATH="$STATE_DIR/bt-audio-guard.lock"
else
  LOG_PATH="$STATE_DIR/bt-audio-guard-$NAME.log"
  LOCK_PATH="$STATE_DIR/bt-audio-guard-$NAME.lock"
fi

mkdir -p "$BIN_DIR" "$CONF_DIR" "$UNIT_DIR"

# ---------- existing install ----------
if [ -e "$TARGET_UNIT" ] && [ "$FORCE" -ne 1 ]; then
  if [ -t 0 ]; then
    read -r -p "$NAME is already installed at $TARGET_UNIT. Reinstall? [y/N] " ans
    case "$ans" in y|Y|yes|YES) ;; *) echo "aborted"; exit 0 ;; esac
  else
    die "already installed ($TARGET_UNIT); pass --force to reinstall"
  fi
fi

# ---------- install ----------
echo "Installing $NAME"
echo "  headset : $MAC"
echo "  binary  : $TARGET_SCRIPT"
echo "  config  : $ENV_FILE"
echo "  unit    : $TARGET_UNIT"

install -m 0755 "$SRC_SCRIPT" "$TARGET_SCRIPT"
cat >"$ENV_FILE" <<EOF
# $NAME configuration — written by install.sh, safe to edit.
# Note: values here apply to the systemd service only; export them in a
# shell when running the script manually. See README.md for details.
BT_GUARD_MAC=$MAC
BT_GUARD_INTERVAL=$INTERVAL
BT_GUARD_LOOKBACK=$LOOKBACK
BT_GUARD_STRIKES=$STRIKES
BT_GUARD_COOLDOWN=$COOLDOWN
BT_GUARD_DRY_RUN=$DRY_RUN
BT_GUARD_LOG=$LOG_PATH
BT_GUARD_LOCK=$LOCK_PATH
# Optional escalation (driver rebind; disruptive, off by default):
# BT_GUARD_ESCALATE=1
# BT_GUARD_ESCALATE_AFTER=3
# BT_GUARD_REBIND_CMD=/usr/local/bin/bt-rebind.sh
EOF
chmod 0644 "$ENV_FILE"

sed -e "s|@EXEC@|$TARGET_SCRIPT|" -e "s|@ENVFILE@|$ENV_FILE|" "$SRC_UNIT" >"$TARGET_UNIT"

if [ "$MANAGE_SYSTEMD" -eq 1 ]; then
  systemctl --user daemon-reload
  if [ "$NO_START" -eq 1 ]; then
    systemctl --user enable "$NAME"
  else
    systemctl --user enable --now "$NAME"
  fi
else
  echo "  non-default prefix: unit written but NOT loaded by your user manager"
fi

# ---------- verify ----------
if [ "$MANAGE_SYSTEMD" -eq 0 ]; then
  note "skipped systemd health check (custom prefix)"
elif [ "$NO_START" -eq 1 ]; then
  note "unit enabled, service left stopped (--no-start)"
else
  sleep 1
  if systemctl --user is-active --quiet "$NAME"; then
    echo "✔ $NAME is active"
  else
    echo "✘ $NAME is not active — check:" >&2
    echo "    journalctl --user -u $NAME -n 40" >&2
    exit 1
  fi
fi

[ "$DRY_RUN" = "1" ] && echo "  mode: DRY-RUN (logs decisions only)"

echo
echo "Next steps:"
echo "  ( set -a; . $ENV_FILE; set +a; $TARGET_SCRIPT --status )   # config-aware status"
echo "  tail -f $LOG_PATH"
[ "$MANAGE_SYSTEMD" -eq 1 ] && echo "  systemctl --user restart $NAME     # after editing $ENV_FILE"
