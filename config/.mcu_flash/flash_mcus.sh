#!/usr/bin/env bash
# Build Kalico from ~/klipper and flash it onto trident's MCUs with Katapult.
#
#   flash_mcus.sh [--dry-run] [--force] [all | mcu | H36Can ...]
#
# Boards (both on can0, both with Katapult as bootloader):
#   H36Can  FYSETC H36 Combo toolhead     h36.config      plain CAN node
#   mcu     BTT Manta M8P V2 (STM32H723)  mantaM8.config  USB-CAN bridge for can0
# The bridge is always flashed last: flashing it drops can0, which the
# toolhead needs. Katapult's flashtool.py spots the bridge on its own,
# reboots it into Katapult-USB and flashes over the USB serial port.
#
# The Cartographer is not handled here: it runs Cartographer's own firmware,
# flashed with ~/cartographer_firmware/scripts/firmware.py.
#
# Klipper is stopped for the flash and started again on exit. systemd-networkd
# owns can0 (/etc/systemd/network/25-can.network) and brings it back up whenever
# the bridge re-enumerates; this script only waits for that, and raises can0 by
# hand if networkd hasn't within 20s.
#
# The FLASH_* macros run this through flash-mcus@.service so it survives
# Klipper being stopped. Output: ~/printer_data/logs/flash_mcus.log

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CONFIG_DIR="${HOME}/printer_data/config"
KLIPPER_DIR="${HOME}/klipper"
FLASHTOOL="${HOME}/katapult/scripts/flashtool.py"
MOONRAKER="http://localhost:7125"
CAN_IF="can0"
CAN_BITRATE=1000000
CAN_TXQUEUELEN=1024
BUILD_DIR="/var/tmp/flash_mcus"

# name | file holding its [mcu] section | Kconfig template | flash order
BOARDS=(
  "H36Can|H36_Combo_Config.cfg|h36.config|1"
  "mcu|printer.cfg|mantaM8.config|2"
)

DRY_RUN=0
FORCE=0
TARGETS=()

usage() { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) TARGETS+=("$1") ;;
  esac
  shift
done
[[ ${#TARGETS[@]} -eq 0 ]] && TARGETS=(all)

log() { echo "[$(date +%T)] $*"; }
die() { echo "[$(date +%T)] ERROR: $*" >&2; exit 1; }

# canbus_uuid from the [mcu <name>] section of a cfg file
mcu_uuid() {
  local name="$1" file="$2" hdr
  [[ "$name" == mcu ]] && hdr="[mcu]" || hdr="[mcu $name]"
  awk -v hdr="$hdr" '
    { sub(/#.*/, "") }
    /^[[:space:]]*\[/ { s = $0; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); insec = (s == hdr); next }
    insec && /^[[:space:]]*canbus_uuid[[:space:]]*:/ {
      sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit
    }' "$file"
}

# Running firmware version of every MCU, as "name<TAB>version", while Klipper is ready
running_versions() {
  curl -s --max-time 5 "${MOONRAKER}/printer/objects/query?mcu&mcu%20H36Can" 2>/dev/null |
    python3 -c '
import sys, json
try:
    st = json.load(sys.stdin)["result"]["status"]
except Exception:
    sys.exit(0)
for k, v in st.items():
    print((k[4:] if k.startswith("mcu ") else k) + "\t" + v.get("mcu_version", ""))
' || true
}

klippy_state() {
  curl -s --max-time 3 "${MOONRAKER}/printer/info" 2>/dev/null |
    python3 -c 'import sys,json; print(json.load(sys.stdin)["result"]["state"])' 2>/dev/null || true
}

# ------------------------------------------------------------------ plan
[[ -f "$KLIPPER_DIR/Makefile" ]] || die "No Klipper source at $KLIPPER_DIR"
[[ -f "$FLASHTOOL" ]] || die "Katapult flashtool not found at $FLASHTOOL"

TARGET_VERSION=$(git -C "$KLIPPER_DIR" describe --always --tags --long --dirty)
declare -A RUNNING
if [[ "$(klippy_state)" == ready ]]; then
  while IFS=$'\t' read -r n v; do [[ -n "$n" ]] && RUNNING[$n]="$v"; done < <(running_versions)
fi

for t in "${TARGETS[@]}"; do
  [[ "$t" == all ]] && continue
  printf '%s\n' "${BOARDS[@]}" | cut -d'|' -f1 | grep -qx "$t" || die "Unknown MCU '$t' (known: mcu, H36Can)"
done

PLAN=()   # "order|name|uuid|template"
for row in "${BOARDS[@]}"; do
  IFS='|' read -r name cfg template order <<< "$row"
  if [[ " ${TARGETS[*]} " != *" all "* && " ${TARGETS[*]} " != *" $name "* ]]; then
    continue
  fi
  uuid=$(mcu_uuid "$name" "$CONFIG_DIR/$cfg")
  [[ -n "$uuid" ]] || die "No canbus_uuid for [mcu $name] in $CONFIG_DIR/$cfg"
  [[ -f "$SCRIPT_DIR/$template" ]] || die "Missing build config $SCRIPT_DIR/$template"
  running="${RUNNING[$name]:-unknown}"
  if [[ $FORCE -eq 0 && "$running" == "$TARGET_VERSION" ]]; then
    log "$name: already on $TARGET_VERSION, skipping (--force to reflash)"
    continue
  fi
  log "$name: $running -> $TARGET_VERSION  (uuid $uuid, $template)"
  PLAN+=("$order|$name|$uuid|$template")
done

[[ ${#PLAN[@]} -gt 0 ]] || { log "Nothing to flash."; exit 0; }
mapfile -t PLAN < <(printf '%s\n' "${PLAN[@]}" | sort -t'|' -k1,1n)

if [[ $DRY_RUN -eq 1 ]]; then
  log "Dry run: would build and flash, in order: $(printf '%s\n' "${PLAN[@]}" | cut -d'|' -f2 | paste -sd' ')"
  exit 0
fi

sudo -n systemctl --version >/dev/null 2>&1 && sudo -n /usr/sbin/ip -V >/dev/null 2>&1 ||
  die "Needs passwordless sudo for systemctl and ip"

state=$(curl -s --max-time 3 "${MOONRAKER}/printer/objects/query?print_stats=state" 2>/dev/null |
  python3 -c 'import sys,json; print(json.load(sys.stdin)["result"]["status"]["print_stats"]["state"])' 2>/dev/null || true)
[[ "$state" == printing || "$state" == paused ]] && die "Printer is $state; refusing to flash"

# ------------------------------------------------------------------ build
# Build everything before touching any board, so a failed build leaves the
# printer untouched. ~/klipper/.config is restored afterwards.
mkdir -p "$BUILD_DIR"
saved_config=""
if [[ -f "$KLIPPER_DIR/.config" ]]; then
  saved_config="$BUILD_DIR/klipper.config.saved"
  cp -f "$KLIPPER_DIR/.config" "$saved_config"
fi
restore_config() { [[ -n "$saved_config" ]] && cp -f "$saved_config" "$KLIPPER_DIR/.config" || true; }

for p in "${PLAN[@]}"; do
  IFS='|' read -r _ name _ template <<< "$p"
  log "=== Building $name ($template)"
  cp -f "$SCRIPT_DIR/$template" "$KLIPPER_DIR/.config"
  if ! (cd "$KLIPPER_DIR" && make olddefconfig >/dev/null && make clean >/dev/null && make -j"$(nproc)" >/dev/null); then
    restore_config
    die "Build failed for $name; nothing was flashed"
  fi
  cp -f "$KLIPPER_DIR/out/klipper.bin" "$BUILD_DIR/$name.bin"
  log "$name: $(stat -c %s "$BUILD_DIR/$name.bin") bytes"
done
restore_config

# ------------------------------------------------------------------ flash
can_up() {
  for _ in $(seq 1 20); do
    ip link show "$CAN_IF" 2>/dev/null | grep -q 'state UP' && return 0
    sleep 1
  done
  log "WARNING: $CAN_IF not up after 20s, raising it by hand"
  sudo -n ip link set "$CAN_IF" down 2>/dev/null || true
  sudo -n ip link set "$CAN_IF" up type can bitrate "$CAN_BITRATE"
  sudo -n ip link set "$CAN_IF" txqueuelen "$CAN_TXQUEUELEN"
}

KLIPPER_STOPPED=0
finish() {
  rc=$?
  if [[ $KLIPPER_STOPPED -eq 1 ]]; then
    # A bridge flash drops can0; wait for networkd to bring it back first.
    can_up || log "WARNING: $CAN_IF is not up"
    log "Starting Klipper"
    sudo -n systemctl start klipper || log "WARNING: Klipper failed to start"
    for _ in $(seq 1 45); do [[ "$(klippy_state)" == ready ]] && break; sleep 2; done
    log "Klipper state: $(klippy_state)"
    running_versions | while IFS=$'\t' read -r n v; do log "  $n: $v"; done
  fi
  [[ $rc -eq 0 ]] && log "Done." || log "FAILED (exit $rc)"
}
trap finish EXIT

log "Stopping Klipper"
sudo -n systemctl stop klipper
KLIPPER_STOPPED=1
can_up

for p in "${PLAN[@]}"; do
  IFS='|' read -r _ name uuid _ <<< "$p"
  log "=== Flashing $name (uuid $uuid)"
  can_up
  python3 "$FLASHTOOL" -i "$CAN_IF" -u "$uuid" -f "$BUILD_DIR/$name.bin"
  sleep 3
done
