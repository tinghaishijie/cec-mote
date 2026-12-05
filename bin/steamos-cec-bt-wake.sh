#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_NAME="$(basename "$0")"
MODE="install"
COMPONENT="all"
YES=0
EXPECTED_CONFIG_VERSION=3

CEC_DEVICE="${CEC_DEVICE:-/dev/cec0}"
CEC_DEST="com.steampowered.CecDaemon1"
CEC_INTERFACE="com.steampowered.CecDaemon1.CecDevice1"
CEC_OBJECT_PATH=""

VAR_LIB_DIR="/var/lib/steamos-cec-bt-wake"
LEGACY_HELPER_DIR="/etc/steamos-cec-bt-wake"
CEC_STATE_FILE="$VAR_LIB_DIR/cec-state.conf"
BT_STATE_FILE="$VAR_LIB_DIR/bluetooth-state.conf"
CEC_WAKE_POLICY_FILE="$VAR_LIB_DIR/cec-wake-policy.conf"
STATE_FILE="$VAR_LIB_DIR/state.conf"
LEGACY_STATE_FILE="/etc/steamos-cec-bt-wake.conf"
CEC_SLEEP_SERVICE="/etc/systemd/system/cec-sleep.service"
CEC_WAKE_SERVICE="/etc/systemd/system/cec-wake.service"
CEC_STREAM_WATCH_SERVICE="/etc/systemd/system/cec-stream-watch.service"
CEC_STARTUP_SERVICE="/etc/systemd/system/cec-startup.service"
BT_WAKE_SERVICE="/etc/systemd/system/bt-wakeup.service"
BT_WAKE_RULE="/etc/udev/rules.d/91-bluetooth-wakeup.rules"
CEC_HELPER="$VAR_LIB_DIR/cec-control"
BT_HELPER="$VAR_LIB_DIR/enable-bluetooth-wakeup"
LEGACY_CEC_HELPER="$LEGACY_HELPER_DIR/cec-control"
LEGACY_BT_HELPER="$LEGACY_HELPER_DIR/enable-bluetooth-wakeup"
MTK_RULE="/etc/udev/rules.d/99-btusb-mediatek.rules"
GAMEPAD_FIX_RULE="/etc/udev/rules.d/72-cec-mote-bt-gamepad-stall.rules"
GAMEPAD_FIX_HELPER="$VAR_LIB_DIR/gamepad-battery-lock"
GAMEPAD_FIX_MODULES="/etc/modules-load.d/cec-mote-hid-microsoft.conf"
# HID device names (bus:vendor:product) of Bluetooth controllers that claim to
# be an Xbox Wireless Controller but never answer HID GET_REPORT, e.g. the
# Flydigi VADER3. Bus 0005 is Bluetooth.
GAMEPAD_FIX_HID_MATCH="0005:045E:02E0"
ATOMIC_UPDATE_KEEP_DIR="/etc/atomic-update.conf.d"
ATOMIC_UPDATE_KEEP_FILE="$ATOMIC_UPDATE_KEEP_DIR/steamos-cec-bt-wake.conf"

DESKTOP_USER=""
DESKTOP_UID=""
CEC_PHYSICAL_ADDRESS_DETECTED=""
CEC_PHYSICAL_INTEGER_DETECTED=""
BT_PATH=""
BT_VENDOR="${BT_VENDOR:-}"
BT_PRODUCT="${BT_PRODUCT:-}"
# Every adapter that gets wake enabled, as "vendor:product". hci numbering is
# not stable across boots, so with several adapters we configure all of them
# instead of whichever one happened to be hci0 at install time.
BT_TARGETS=()
BT_CLASS=""
BT_SUBCLASS=""
BT_PROTOCOL=""
BT_MANUFACTURER=""
BT_NAME=""
STATE_SOURCE=""

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<USAGE
Usage: sudo ./$SCRIPT_NAME [OPTION]

Options:
  --install      Install or refresh configuration (default)
  --verify       Check the current configuration and hardware state
  --uninstall    Remove installed configuration
  --cec          Operate only on the CEC sleep/wake portion
  --bluetooth    Operate only on the Bluetooth wake portion
  --gamepad      Operate only on the Bluetooth controller stall fix (opt-in;
                 not part of --all installs)
  --all          Operate on both portions (default)
  --yes, -y      Accept detected devices without confirmation
  --help, -h     Show this help

Environment overrides:
  CEC_DEVICE=/dev/cec0
  CEC_PHYSICAL_ADDRESS=3.0.0.0
  DESKTOP_USER=username
  BT_VENDOR=0e8d
  BT_PRODUCT=0616
USAGE
}

parse_args() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --install) MODE="install" ;;
      --verify) MODE="verify" ;;
      --uninstall) MODE="uninstall" ;;
      --cec) COMPONENT="cec" ;;
      --bluetooth|--bt) COMPONENT="bluetooth" ;;
      --gamepad) COMPONENT="gamepad" ;;
      --all) COMPONENT="all" ;;
      --yes|-y) YES=1 ;;
      --help|-h) usage; exit 0 ;;
      *) die "Unknown option: $arg" ;;
    esac
  done
}

require_root() {
  [[ $EUID -eq 0 ]] || die "Run this script with sudo."
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

confirm() {
  local prompt="$1"
  (( YES )) && return 0
  read -r -p "$prompt [Y/n] " reply
  [[ -z "$reply" || "$reply" =~ ^[Yy]$ ]]
}

configure_cec_device() {
  local cec_index
  [[ "$CEC_DEVICE" =~ ^/dev/cec([0-9]+)$ ]] || die "CEC_DEVICE must look like /dev/cec0."
  cec_index="${BASH_REMATCH[1]}"
  CEC_OBJECT_PATH="/com/steampowered/CecDaemon1/Devices/Cec${cec_index}"
}

detect_desktop_user() {
  if [[ -n "${DESKTOP_USER:-}" ]]; then
    id "$DESKTOP_USER" >/dev/null 2>&1 || die "DESKTOP_USER '$DESKTOP_USER' does not exist."
    printf '%s\n' "$DESKTOP_USER"
    return
  fi

  if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    printf '%s\n' "$SUDO_USER"
    return
  fi

  local user
  user="$(loginctl list-sessions --no-legend 2>/dev/null | awk '$3 != "root" {print $3; exit}')"
  [[ -n "$user" ]] || user="$(
    find /run/user -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null |
      while read -r uid; do getent passwd "$uid" | cut -d: -f1; done |
      head -n1
  )"
  [[ -n "$user" ]] || die "Could not detect the desktop user. Re-run with DESKTOP_USER=yourname."
  printf '%s\n' "$user"
}

run_as_desktop_user() {
  [[ -n "${DESKTOP_USER:-}" && -n "${DESKTOP_UID:-}" ]] || die "Desktop user context is not initialized."
  runuser -u "$DESKTOP_USER" -- env \
    XDG_RUNTIME_DIR="/run/user/$DESKTOP_UID" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$DESKTOP_UID/bus" \
    "$@"
}

validate_physical_address_format() {
  local pa="$1"
  local normalized="${pa,,}"
  local a b c d
  IFS='.' read -r a b c d <<<"$normalized"
  [[ "$a" =~ ^[0-9a-f]$ && "$b" =~ ^[0-9a-f]$ && "$c" =~ ^[0-9a-f]$ && "$d" =~ ^[0-9a-f]$ ]]
}

validate_physical_address() {
  local pa="${1,,}"
  validate_physical_address_format "$pa" || return 1
  [[ "$pa" != "f.f.f.f" ]]
}

validate_physical_integer() {
  local value="$1"
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  (( value >= 0 && value <= 65535 )) || return 1
}

physical_to_integer() {
  local pa="${1,,}" a b c d
  validate_physical_address_format "$pa" || die "Invalid CEC physical address: $1"
  IFS='.' read -r a b c d <<<"$pa"
  printf '%d\n' "$(( (16#$a << 12) | (16#$b << 8) | (16#$c << 4) | 16#$d ))"
}

integer_to_physical() {
  local value="$1"
  validate_physical_integer "$value" || die "Invalid CEC physical address integer: $value"
  printf '%x.%x.%x.%x\n' \
    $(( (value >> 12) & 0xf )) \
    $(( (value >> 8) & 0xf )) \
    $(( (value >> 4) & 0xf )) \
    $(( value & 0xf ))
}

parse_cec_physical_address_from_output() {
  sed -nE \
    's/^[[:space:]]*Physical Address[[:space:]]*:[[:space:]]*(([0-9A-Fa-f]\.){3}[0-9A-Fa-f])[[:space:]]*$/\1/p'
}

get_cecd_physical_address_integer() {
  local output value
  output="$(run_as_desktop_user busctl --user get-property \
    "$CEC_DEST" "$CEC_OBJECT_PATH" "$CEC_INTERFACE" PhysicalAddress 2>/dev/null)" || return 1
  value="$(awk 'NR==1 {print $2}' <<<"$output")"
  validate_physical_integer "$value" || return 1
  printf '%s\n' "$value"
}

detect_cec_physical_address() {
  [[ -e "$CEC_DEVICE" ]] || die "$CEC_DEVICE does not exist. Confirm the CEC-capable adapter is connected."

  if [[ -n "${CEC_PHYSICAL_ADDRESS:-}" ]]; then
    validate_physical_address "$CEC_PHYSICAL_ADDRESS" || die "Invalid CEC_PHYSICAL_ADDRESS override: $CEC_PHYSICAL_ADDRESS"
    CEC_PHYSICAL_ADDRESS_DETECTED="${CEC_PHYSICAL_ADDRESS,,}"
    CEC_PHYSICAL_INTEGER_DETECTED="$(physical_to_integer "$CEC_PHYSICAL_ADDRESS_DETECTED")"
    return
  fi

  local live_integer output
  if command_exists busctl; then
    live_integer="$(get_cecd_physical_address_integer || true)"
    if [[ -n "$live_integer" ]]; then
      CEC_PHYSICAL_ADDRESS_DETECTED="$(integer_to_physical "$live_integer")"
      if validate_physical_address "$CEC_PHYSICAL_ADDRESS_DETECTED"; then
        CEC_PHYSICAL_INTEGER_DETECTED="$live_integer"
        return
      fi
      warn "cecd reported an unusable CEC physical address: $CEC_PHYSICAL_ADDRESS_DETECTED"
    fi
  fi

  command_exists cec-ctl || die "cec-ctl is required when cecd did not expose PhysicalAddress. Install v4l-utils first."

  output="$(cec-ctl -d "$CEC_DEVICE" --give-device-power-status 2>&1 || true)"
  CEC_PHYSICAL_ADDRESS_DETECTED="$(
    printf '%s\n' "$output" | parse_cec_physical_address_from_output | head -n1
  )"

  if [[ -z "$CEC_PHYSICAL_ADDRESS_DETECTED" ]]; then
    printf '%s\n' "$output" >&2
    die "Could not determine the labeled CEC physical address from cec-ctl output."
  fi

  validate_physical_address "$CEC_PHYSICAL_ADDRESS_DETECTED" || die "cec-ctl returned an invalid CEC physical address: $CEC_PHYSICAL_ADDRESS_DETECTED"
  CEC_PHYSICAL_INTEGER_DETECTED="$(physical_to_integer "$CEC_PHYSICAL_ADDRESS_DETECTED")"
}

list_all_usb_device_paths() {
  local dev base
  for dev in /sys/bus/usb/devices/*; do
    [[ -f "$dev/idVendor" && -f "$dev/idProduct" ]] || continue
    base="$(basename "$dev")"
    [[ "$base" == *:* ]] && continue
    printf '%s\n' "$dev"
  done
}

format_usb_candidate() {
  local dev="$1"
  local base vendor product manufacturer product_name class subclass protocol
  base="$(basename "$dev")"
  vendor="$(<"$dev/idVendor")"
  product="$(<"$dev/idProduct")"
  class="$(cat "$dev/bDeviceClass" 2>/dev/null || true)"
  subclass="$(cat "$dev/bDeviceSubClass" 2>/dev/null || true)"
  protocol="$(cat "$dev/bDeviceProtocol" 2>/dev/null || true)"
  manufacturer="$(cat "$dev/manufacturer" 2>/dev/null || true)"
  product_name="$(cat "$dev/product" 2>/dev/null || true)"
  printf '%s|%s|%s|%s|%s|%s|%s|%s\n' \
    "$base" "$vendor" "$product" "$class" "$subclass" "$protocol" "$manufacturer" "$product_name"
}

list_bt_candidates() {
  local hci dev usb_parent
  declare -A seen=()

  for hci in /sys/class/bluetooth/hci*; do
    [[ -e "$hci" ]] || continue
    dev="$(readlink -f "$hci/device" 2>/dev/null || true)"
    [[ -n "$dev" ]] || continue
    usb_parent=""

    while [[ "$dev" != "/" ]]; do
      if [[ -f "$dev/idVendor" && -f "$dev/idProduct" ]]; then
        usb_parent="$dev"
        break
      fi
      dev="$(dirname "$dev")"
    done

    [[ -n "$usb_parent" ]] || continue
    [[ -n "${seen[$usb_parent]:-}" ]] && continue
    seen[$usb_parent]=1
    format_usb_candidate "$usb_parent"
  done
}

select_line_from_candidates() {
  local prompt="$1"
  shift
  local candidates=("$@")
  local index

  ((${#candidates[@]} > 0)) || return 1

  if ((${#candidates[@]} == 1)); then
    printf '%s\n' "${candidates[0]}"
    return 0
  fi

  printf '%s\n' "$prompt" >&2
  for index in "${!candidates[@]}"; do
    IFS='|' read -r path vendor product class subclass protocol manufacturer name <<<"${candidates[$index]}"
    printf '  %d) %s  %s:%s  %s %s\n' "$((index + 1))" "$path" "$vendor" "$product" "$manufacturer" "$name" >&2
  done

  if (( YES )); then
    printf '%s\n' "${candidates[0]}"
    return 0
  fi

  read -r -p "Choose the Bluetooth device [1-${#candidates[@]}]: " index
  [[ "$index" =~ ^[0-9]+$ ]] && (( index >= 1 && index <= ${#candidates[@]} )) || die "Invalid selection."
  printf '%s\n' "${candidates[$((index - 1))]}"
}

find_usb_candidates_by_vidpid() {
  local vendor="${1,,}" product="${2,,}" dev device_vendor device_product
  for dev in /sys/bus/usb/devices/*; do
    [[ -f "$dev/idVendor" && -f "$dev/idProduct" ]] || continue
    [[ "$(basename "$dev")" == *:* ]] && continue
    device_vendor="$(<"$dev/idVendor")"
    device_product="$(<"$dev/idProduct")"
    [[ "${device_vendor,,}" == "$vendor" && "${device_product,,}" == "$product" ]] || continue
    format_usb_candidate "$dev"
  done
}

select_bt_device() {
  local selected_line
  local candidates=()

  if [[ -n "${BT_VENDOR:-}" && -n "${BT_PRODUCT:-}" ]]; then
    mapfile -t candidates < <(find_usb_candidates_by_vidpid "$BT_VENDOR" "$BT_PRODUCT")
    ((${#candidates[@]} > 0)) || die "No USB device matched BT_VENDOR=$BT_VENDOR BT_PRODUCT=$BT_PRODUCT."
    selected_line="$(select_line_from_candidates "Detected matching USB devices:" "${candidates[@]}")"
  else
    mapfile -t candidates < <(list_bt_candidates)
    ((${#candidates[@]} > 0)) || die "No Bluetooth HCI controller with a USB parent was detected."
    if (( YES )) && ((${#candidates[@]} > 1)); then
      # Unattended install with several adapters: enable wake on all of them.
      local line path vendor product rest
      for line in "${candidates[@]}"; do
        IFS='|' read -r path vendor product rest <<<"$line"
        [[ " ${BT_TARGETS[*]} " == *" $vendor:$product "* ]] || BT_TARGETS+=("$vendor:$product")
      done
      selected_line="${candidates[0]}"
    else
      selected_line="$(select_line_from_candidates "Detected Bluetooth USB devices:" "${candidates[@]}")"
    fi
  fi

  IFS='|' read -r BT_PATH BT_VENDOR BT_PRODUCT BT_CLASS BT_SUBCLASS BT_PROTOCOL BT_MANUFACTURER BT_NAME <<<"$selected_line"
  ((${#BT_TARGETS[@]} > 0)) || BT_TARGETS=("$BT_VENDOR:$BT_PRODUCT")
}

write_file() {
  local path="$1" mode="$2"
  install -D -m "$mode" /dev/stdin "$path"
}

ensure_var_layout() {
  install -d -m 0755 "$VAR_LIB_DIR"
}

migrate_legacy_layout() {
  local migrated=0
  ensure_var_layout

  if [[ -r "$LEGACY_STATE_FILE" && ! -e "$STATE_FILE" ]]; then
    install -m 0644 "$LEGACY_STATE_FILE" "$STATE_FILE"
    migrated=1
  fi

  if [[ -r "$LEGACY_CEC_HELPER" && ! -e "$CEC_HELPER" ]]; then
    install -m 0755 "$LEGACY_CEC_HELPER" "$CEC_HELPER"
    migrated=1
  fi

  if [[ -r "$LEGACY_BT_HELPER" && ! -e "$BT_HELPER" ]]; then
    install -m 0755 "$LEGACY_BT_HELPER" "$BT_HELPER"
    migrated=1
  fi

  if [[ -r "$STATE_FILE" ]]; then
    STATE_SOURCE=""
    if read_state_file "$STATE_FILE"; then
      if [[ ! -e "$CEC_STATE_FILE" && -n "${DESKTOP_USER:-}" && -n "${DESKTOP_UID:-}" && -n "${CEC_DEVICE:-}" && -n "${CEC_OBJECT_PATH:-}" && -n "${CEC_PHYSICAL_ADDRESS:-}" && -n "${CEC_PHYSICAL_INTEGER:-}" ]]; then
        cat <<EOF2 | write_file "$CEC_STATE_FILE" 0644
CONFIG_VERSION=${CONFIG_VERSION:-$EXPECTED_CONFIG_VERSION}
DESKTOP_USER=$DESKTOP_USER
DESKTOP_UID=$DESKTOP_UID
CEC_DEVICE=$CEC_DEVICE
CEC_OBJECT_PATH=$CEC_OBJECT_PATH
CEC_PHYSICAL_ADDRESS=$CEC_PHYSICAL_ADDRESS
CEC_PHYSICAL_INTEGER=$CEC_PHYSICAL_INTEGER
EOF2
        migrated=1
      fi

      if [[ ! -e "$BT_STATE_FILE" && -n "${BT_VENDOR:-}" && -n "${BT_PRODUCT:-}" ]]; then
        cat <<EOF2 | write_file "$BT_STATE_FILE" 0644
CONFIG_VERSION=${CONFIG_VERSION:-$EXPECTED_CONFIG_VERSION}
BT_VENDOR=$BT_VENDOR
BT_PRODUCT=$BT_PRODUCT
EOF2
        migrated=1
      fi
    fi
  fi

  cleanup_legacy_state_files

  if (( migrated == 1 )); then
    log "Migrated legacy install data into $VAR_LIB_DIR"
  fi
}

cleanup_legacy_state_files() {
  if [[ -e "$CEC_STATE_FILE" && -e "$BT_STATE_FILE" ]]; then
    rm -f "$STATE_FILE" "$LEGACY_STATE_FILE"
  fi
}

atomic_keep_paths() {
  cat <<EOF2
/etc/steamos-cec-bt-wake.conf
/etc/steamos-cec-bt-wake/**
/etc/systemd/system/cec-sleep.service
/etc/systemd/system/cec-wake.service
/etc/systemd/system/cec-stream-watch.service
/etc/systemd/system/cec-startup.service
/etc/systemd/system/bt-wakeup.service
/etc/udev/rules.d/91-bluetooth-wakeup.rules
/etc/udev/rules.d/99-btusb-mediatek.rules
/etc/udev/rules.d/72-cec-mote-bt-gamepad-stall.rules
/etc/modules-load.d/cec-mote-hid-microsoft.conf
/etc/atomic-update.conf.d/steamos-cec-bt-wake.conf
EOF2
}

atomic_keep_paths_for_component() {
  local component="$1"
  case "$component" in
    cec)
      cat <<EOF2
/etc/systemd/system/cec-sleep.service
/etc/systemd/system/cec-wake.service
/etc/systemd/system/cec-stream-watch.service
/etc/systemd/system/cec-startup.service
/etc/atomic-update.conf.d/steamos-cec-bt-wake.conf
EOF2
      ;;
    bluetooth)
      cat <<EOF2
/etc/systemd/system/bt-wakeup.service
/etc/udev/rules.d/91-bluetooth-wakeup.rules
/etc/atomic-update.conf.d/steamos-cec-bt-wake.conf
EOF2
      ;;
    gamepad)
      cat <<EOF2
/etc/udev/rules.d/72-cec-mote-bt-gamepad-stall.rules
/etc/modules-load.d/cec-mote-hid-microsoft.conf
/etc/atomic-update.conf.d/steamos-cec-bt-wake.conf
EOF2
      ;;
    *)
      atomic_keep_paths
      ;;
  esac
}

write_atomic_update_keep_list() {
  install -d -m 0755 "$ATOMIC_UPDATE_KEEP_DIR"
  {
    printf '# Preserve steamos-cec-bt-wake files across SteamOS atomic updates.\n'
    atomic_keep_paths
  } | write_file "$ATOMIC_UPDATE_KEEP_FILE" 0644
}

remove_atomic_update_keep_list() {
  rm -f "$ATOMIC_UPDATE_KEEP_FILE"
}

install_cec_helper() {
  generate_cec_helper_content | write_file "$CEC_HELPER" 0755
}

# Seed the wake-policy file with the default (skip TV wake on network/WoL resume)
# only when it does not already exist, so a reinstall never overwrites a choice
# the user made from the plugin UI.
ensure_cec_wake_policy_default() {
  [[ -e "$CEC_WAKE_POLICY_FILE" ]] && return 0
  cat <<EOF2 | write_file "$CEC_WAKE_POLICY_FILE" 0644
# Skip the CEC TV wake when the resume was triggered by the network (Wake-on-LAN),
# e.g. a Moonlight stream. Set to 0 to always wake the TV on resume.
SKIP_CEC_WAKE_ON_NETWORK=1
EOF2
}

generate_cec_helper_content() {
  cat <<EOF2
#!/usr/bin/env bash
set -euo pipefail

ACTION="\${1:?action required}"
ACTIVE_SOURCE="\${2:-}"
CEC_DEST="$CEC_DEST"
CEC_OBJECT_PATH="$CEC_OBJECT_PATH"
CEC_INTERFACE="$CEC_INTERFACE"
POLICY_FILE="$VAR_LIB_DIR/cec-wake-policy.conf"
STREAM_WATCH_SECONDS=300
STREAM_WATCH_INTERVAL=2
TV_GUARD_HELD=0
BOOT_BUS_WAIT_SECONDS=180
BOOT_SETTLE_SECONDS=5
# Snapshot of the streaming devices present at the last suspend. Lives in the
# user's tmpfs runtime dir: it survives suspend/resume but is wiped on reboot, so
# it never carries stale state across a full power cycle.
STREAM_BASELINE_FILE="\${XDG_RUNTIME_DIR:-/tmp}/steamos-cec-bt-wake-stream-baseline"

log()  { printf 'cec-control: %s\n' "\$*" >&2; }
warn() { printf 'cec-control: %s\n' "\$*" >&2; }

# The gate is on by default; the policy file only exists to let the user turn it
# off from the plugin UI without reinstalling.
skip_cec_wake_on_network() {
  local value=1 line
  if [[ -r "\$POLICY_FILE" ]]; then
    line="\$(sed -n 's/^SKIP_CEC_WAKE_ON_NETWORK=//p' "\$POLICY_FILE" | tail -n1)"
    [[ -n "\$line" ]] && value="\$line"
  fi
  [[ "\$value" == "1" || "\${value,,}" == "true" ]]
}

# Epoch second of the most recent resume from suspend (or of this boot, if the
# machine has not slept yet). Anything Sunshine logged after this point belongs
# to the current wake cycle.
last_resume_epoch() {
  local ts
  ts="\$(journalctl -k -b -q -g 'PM: suspend exit' -n 1 -o short-unix --no-pager 2>/dev/null | awk '{print int(\$1)}' || true)"
  if [[ -z "\$ts" ]]; then
    ts=\$(( \$(date +%s) - \$(cut -d. -f1 /proc/uptime) ))
  fi
  printf '%s\n' "\$ts"
}

# Primary signal: Sunshine's own "CLIENT CONNECTED" / "CLIENT DISCONNECTED" lines
# in the journal. True when the newest such line since the last resume is a
# CONNECTED. This does not depend on how Sunshine names its virtual input
# devices (newer builds use "libvirtualhid ..." instead of "... passthrough" and
# keep them around after the client leaves), and a stream left over from before
# the suspend never counts because its CONNECTED line predates the resume.
journal_stream_active() {
  local since last
  since="\$(last_resume_epoch)"
  last="\$(journalctl -b -q --since "@\$since" -o cat --no-pager \
    -g 'Info: CLIENT (CONNECTED|DISCONNECTED)' -n 1 2>/dev/null || true)"
  [[ "\$last" == *"CLIENT CONNECTED"* ]]
}

# Legacy signal for older Sunshine builds: session-only "... passthrough" uinput
# devices (everything except the always-present mouse/keyboard ones), one stable
# id (its /sys/class/input/inputN name) per line.
list_stream_devices() {
  local f name
  for f in /sys/class/input/*/name; do
    [[ -r "\$f" ]] || continue
    name="\$(cat "\$f" 2>/dev/null)"
    case "\$name" in
      "Mouse passthrough"*|"Keyboard passthrough"*) continue ;;
      *passthrough*) basename "\$(dirname "\$f")" ;;
    esac
  done
}

# True if a streaming session started since the last resume: either Sunshine
# logged a client connection (see journal_stream_active), or a legacy session-only
# passthrough device is present that was not there at the last suspend (see
# STREAM_BASELINE_FILE).
streaming_session_active() {
  local current baseline
  journal_stream_active && return 0
  current="\$(list_stream_devices | sort -u)"
  [[ -n "\$current" ]] || return 1
  if [[ -r "\$STREAM_BASELINE_FILE" ]]; then
    baseline="\$(sort -u "\$STREAM_BASELINE_FILE" 2>/dev/null || true)"
  else
    baseline=""
  fi
  comm -23 <(printf '%s\n' "\$current") <(printf '%s\n' "\$baseline") | grep -q .
}

# Record the streaming devices present right now as the baseline to diff against
# on the next resume. Called just before we suspend.
snapshot_stream_baseline() {
  list_stream_devices | sort -u > "\$STREAM_BASELINE_FILE" 2>/dev/null || true
}

restart_cecd() {
  # A stream guard (see hold_tv_guard) may have left cecd masked; an explicit
  # standby/wake always takes precedence over it.
  systemctl --user unmask --runtime cecd.service >/dev/null 2>&1 || true
  if ! systemctl --user restart cecd.service >/dev/null 2>&1; then
    warn "Failed to restart cecd.service"
  fi
}

# Give cecd back after hold_tv_guard. Safe to call when no guard is held.
release_tv_guard() {
  [[ "\$TV_GUARD_HELD" == "1" ]] || return 0
  TV_GUARD_HELD=0
  systemctl --user unmask --runtime cecd.service >/dev/null 2>&1 || true
  systemctl --user start cecd.service >/dev/null 2>&1 || warn "Failed to start cecd.service"
  log "Stream guard released; cecd is running again"
}

# Keep the TV off for as long as the stream that made us turn it off lasts.
# Steam asks cecd to wake the TV on every Guide/Steam button press (including
# the ones a streaming client sends) and ignores its own CEC settings when
# doing so, so the only way to stop it is to take cecd away: stop it and mask
# it for this session, so D-Bus activation cannot bring it back. The mask is a
# runtime one (it lives in XDG_RUNTIME_DIR), so a reboot or logout clears it
# even if we never get to release it. Returns once the stream has ended or the
# machine has been through a suspend (the pre-suspend standby unmasks cecd
# itself), with cecd running again.
hold_tv_guard() {
  local cycle="\$1"
  log "Stopping cecd until the stream ends so button presses cannot wake the TV"
  TV_GUARD_HELD=1
  systemctl --user mask --runtime cecd.service >/dev/null 2>&1 || warn "Failed to mask cecd.service"
  systemctl --user stop cecd.service >/dev/null 2>&1 || warn "Failed to stop cecd.service"
  while streaming_session_active && [[ "\$(last_resume_epoch)" == "\$cycle" ]]; do
    sleep "\$STREAM_WATCH_INTERVAL"
  done
  release_tv_guard
}

wait_for_cecd_object() {
  local attempt
  for attempt in \$(seq 1 10); do
    if busctl --user get-property "\$CEC_DEST" "\$CEC_OBJECT_PATH" "\$CEC_INTERFACE" Active >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  warn "Timed out waiting for \$CEC_OBJECT_PATH on D-Bus"
  return 1
}

call_cec() {
  local method="\$1"
  shift
  local attempt output rc

  for attempt in 1 2 3; do
    if output="\$(gdbus call --session --dest "\$CEC_DEST" --object-path "\$CEC_OBJECT_PATH" --method "\$CEC_INTERFACE.\$method" "\$@" 2>&1)"; then
      [[ -n "\$output" ]] && log "\$method: \$output"
      return 0
    else
      rc=\$?
    fi

    if [[ -n "\$output" ]]; then
      warn "\$method attempt \$attempt failed: \$output"
    else
      warn "\$method attempt \$attempt failed"
    fi

    if grep -q 'TxError.Nack' <<<"\$output"; then
      sleep 1
      continue
    fi

    return "\$rc"
  done

  return 1
}

main() {
  case "\$ACTION" in
    standby)
      # Record which streaming devices exist now, so the next resume can tell a
      # leftover pre-suspend stream from a genuinely new post-resume one.
      snapshot_stream_baseline
      restart_cecd
      wait_for_cecd_object || true
      sleep 2
      call_cec Standby 0 || warn "Standby command failed"
      ;;
    boot)
      # Started at boot before the user session exists: wait for the session bus
      # that hosts cecd, give gamescope a moment to bring the display up, then run
      # the regular wake sequence below.
      local waited=0
      until [[ -S "\${XDG_RUNTIME_DIR:-}/bus" ]]; do
        if (( waited >= BOOT_BUS_WAIT_SECONDS )); then
          warn "Timed out waiting for the session bus; not waking the TV"
          exit 0
        fi
        sleep 1
        waited=\$(( waited + 1 ))
      done
      sleep "\$BOOT_SETTLE_SECONDS"
      ;&
    wake)
      if [[ -z "\$ACTIVE_SOURCE" ]]; then
        warn "Wake requested without an active-source argument"
        exit 0
      fi
      # At resume time a local power-button wake and a WoL-then-stream wake are
      # indistinguishable, so we wake the TV and let cec-stream-watch (ordered
      # After= this service) turn it back off if a stream actually starts. The one
      # exception: if the skip policy is on and a NEW stream (one that appeared
      # since the last suspend, not a leftover from before it) is already up by the
      # time we are about to transmit, this is unambiguously a stream resume, so
      # skip the wake entirely and avoid flashing the TV on just to turn it off.
      restart_cecd
      wait_for_cecd_object || true
      sleep 3
      if skip_cec_wake_on_network && streaming_session_active; then
        log "Streaming session already active at wake; leaving the TV off"
        exit 0
      fi
      call_cec Wake || warn "Wake command failed"
      sleep 2
      call_cec SetActiveSource "\$ACTIVE_SOURCE" || warn "SetActiveSource command failed"
      ;;
    watch-stream)
      # Ordered After= cec-wake.service, so the wake sequence has fully finished
      # before we start polling. Only while the skip policy is on, watch for a real
      # streaming session to appear (the user connects seconds/minutes after the WoL
      # wake) and, when it does, send CEC standby to turn the TV back off. Because we
      # run strictly after the wake, our standby can never be clobbered by a later
      # Wake. Bounded to STREAM_WATCH_SECONDS so a later unrelated stream never
      # interrupts ongoing local use. Once the TV is off we hold it off until the
      # stream ends (see hold_tv_guard), then watch for one more window so a
      # reconnect is treated like the first connection.
      if ! skip_cec_wake_on_network; then
        exit 0
      fi
      local elapsed=0 cycle current_cycle
      cycle="\$(last_resume_epoch)"
      trap release_tv_guard EXIT
      trap 'exit 0' TERM INT
      while (( elapsed < STREAM_WATCH_SECONDS )); do
        # A watcher that is still running when the machine sleeps and resumes
        # again is not restarted by systemd, so start a fresh window ourselves.
        current_cycle="\$(last_resume_epoch)"
        if [[ "\$current_cycle" != "\$cycle" ]]; then
          cycle="\$current_cycle"
          elapsed=0
        fi
        if streaming_session_active; then
          # Never transmit while the wake sequence is still running, or its
          # SetActiveSource would turn the TV straight back on.
          while [[ "\$(systemctl is-active cec-wake.service 2>/dev/null)" == "activating" ]]; do
            sleep 1
          done
          log "Streaming session detected; sending CEC standby to turn the TV off"
          wait_for_cecd_object || true
          call_cec Standby 0 || warn "Standby command failed"
          # A TV that is still booting from the wake may ignore the first
          # standby; repeating it is harmless if the TV is already off.
          sleep 10
          call_cec Standby 0 || warn "Standby command failed"
          hold_tv_guard "\$(last_resume_epoch)"
          cycle="\$(last_resume_epoch)"
          elapsed=0
          continue
        fi
        sleep "\$STREAM_WATCH_INTERVAL"
        elapsed=\$(( elapsed + STREAM_WATCH_INTERVAL ))
      done
      log "No streaming session within \${STREAM_WATCH_SECONDS}s; leaving the TV on"
      ;;
    *)
      warn "Unknown action: \$ACTION"
      exit 2
      ;;
  esac
}

if [[ "\${BASH_SOURCE[0]:-\$0}" == "\$0" ]]; then
  main "\$@"
fi
EOF2
}

install_cec() {
  local desktop_user="$1" desktop_uid="$2" physical="$3" physical_int="$4"

  ensure_var_layout
  install_cec_helper
  ensure_cec_wake_policy_default

  log "Writing CEC sleep and wake services"
  cat <<EOF2 | write_file "$CEC_SLEEP_SERVICE" 0644
[Unit]
Description=CEC TV Standby on Sleep
Before=sleep.target
StopWhenUnneeded=yes

[Service]
Type=oneshot
User=$desktop_user
Environment=XDG_RUNTIME_DIR=/run/user/$desktop_uid
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$desktop_uid/bus
ExecStart=$CEC_HELPER standby

[Install]
WantedBy=sleep.target
EOF2

  cat <<EOF2 | write_file "$CEC_WAKE_SERVICE" 0644
[Unit]
Description=CEC TV Wake on Resume
After=suspend.target

[Service]
Type=oneshot
User=$desktop_user
Environment=XDG_RUNTIME_DIR=/run/user/$desktop_uid
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$desktop_uid/bus
ExecStart=$CEC_HELPER wake $physical_int

[Install]
WantedBy=suspend.target
EOF2

  # Type=exec, not oneshot: the watcher stays up for the whole stream, and a
  # oneshot that is still "activating" would hold up shutdown and hit a start
  # timeout.
  cat <<EOF2 | write_file "$CEC_STREAM_WATCH_SERVICE" 0644
[Unit]
Description=CEC TV Standby when a stream starts after resume
After=suspend.target cec-wake.service

[Service]
Type=exec
User=$desktop_user
Environment=XDG_RUNTIME_DIR=/run/user/$desktop_uid
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$desktop_uid/bus
ExecStart=$CEC_HELPER watch-stream

[Install]
WantedBy=suspend.target
EOF2

  # cecd lives on the desktop user's session bus, which only appears once the
  # display manager logs the user in -- after graphical.target is reached. So
  # this must not be ordered After=graphical.target (that is a cycle with
  # WantedBy= and systemd drops the job); instead Type=exec lets boot continue
  # while the helper waits for the session bus itself.
  cat <<EOF2 | write_file "$CEC_STARTUP_SERVICE" 0644
[Unit]
Description=CEC TV Wake on Boot

[Service]
Type=exec
User=$desktop_user
Environment=XDG_RUNTIME_DIR=/run/user/$desktop_uid
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$desktop_uid/bus
ExecStart=$CEC_HELPER boot $physical_int

[Install]
WantedBy=graphical.target
EOF2

  cat <<EOF2 | write_file "$CEC_STATE_FILE" 0644
CONFIG_VERSION=$EXPECTED_CONFIG_VERSION
DESKTOP_USER=$desktop_user
DESKTOP_UID=$desktop_uid
CEC_DEVICE=$CEC_DEVICE
CEC_OBJECT_PATH=$CEC_OBJECT_PATH
CEC_PHYSICAL_ADDRESS=$physical
CEC_PHYSICAL_INTEGER=$physical_int
EOF2

  cleanup_legacy_state_files
}

install_bt() {
  ensure_var_layout
  ((${#BT_TARGETS[@]} > 0)) || BT_TARGETS=("$BT_VENDOR:$BT_PRODUCT")
  local target helper_args=""
  for target in "${BT_TARGETS[@]}"; do
    helper_args+=" ${target%%:*} ${target##*:}"
  done
  log "Configuring Bluetooth wake for ${BT_TARGETS[*]}"

  cat <<'EOF2' | write_file "$BT_HELPER" 0755
#!/usr/bin/env bash
set -euo pipefail
# Arguments are vendor/product ID pairs. An adapter that is currently
# unplugged is skipped; only fail when none of them is present.
(( $# >= 2 && $# % 2 == 0 )) || { echo "usage: $0 VENDOR PRODUCT [VENDOR PRODUCT...]" >&2; exit 2; }
found=0
while (( $# >= 2 )); do
  vendor="$1"
  product="$2"
  shift 2
  matched=0
  for dev in /sys/bus/usb/devices/*; do
    [[ -f "$dev/idVendor" && -f "$dev/idProduct" && -f "$dev/power/wakeup" ]] || continue
    [[ "$(<"$dev/idVendor")" == "$vendor" && "$(<"$dev/idProduct")" == "$product" ]] || continue
    echo enabled > "$dev/power/wakeup"
    printf 'Enabled wakeup for %s (%s:%s)\n' "$(basename "$dev")" "$vendor" "$product"
    matched=1
    found=1
  done
  (( matched == 1 )) || echo "Bluetooth USB device $vendor:$product not present, skipping" >&2
done
(( found == 1 )) || { echo "No configured Bluetooth USB device found" >&2; exit 1; }
EOF2

  for target in "${BT_TARGETS[@]}"; do
    printf 'ACTION=="add|bind", SUBSYSTEM=="usb", ATTR{idVendor}=="%s", ATTR{idProduct}=="%s", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"\n' \
      "${target%%:*}" "${target##*:}"
  done | write_file "$BT_WAKE_RULE" 0644

  cat <<EOF2 | write_file "$BT_WAKE_SERVICE" 0644
[Unit]
Description=Enable Bluetooth USB wakeup
After=bluetooth.target

[Service]
Type=oneshot
ExecStart=$BT_HELPER$helper_args
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF2

  if [[ " ${BT_TARGETS[*]} " == *" 0e8d:0616 "* ]]; then
    log "Installing the MediaTek MT7921 btusb workaround"
    cat <<'EOF2' | write_file "$MTK_RULE" 0644
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="0e8d", ATTR{idProduct}=="0616", RUN+="/bin/sh -c 'echo 0e8d 0616 > /sys/bus/usb/drivers/btusb/new_id'"
EOF2
  else
    rm -f "$MTK_RULE"
  fi

  cat <<EOF2 | write_file "$BT_STATE_FILE" 0644
CONFIG_VERSION=$EXPECTED_CONFIG_VERSION
BT_VENDOR=$BT_VENDOR
BT_PRODUCT=$BT_PRODUCT
BT_WAKE_TARGETS="${BT_TARGETS[*]}"
EOF2

  cleanup_legacy_state_files
}

# Some Bluetooth controllers pose as an Xbox Wireless Controller but never
# answer HID GET_REPORT, so every request blocks its caller ~3s. Steam's
# controller thread issues such requests through hidraw and by reading the
# controller battery (whose level lives in an input report the controller never
# sends), and input freezes while it waits. Hide both from user programs so
# Steam uses the evdev node and its battery reads fail fast.
install_gamepad_fix() {
  ensure_var_layout
  log "Installing the Bluetooth controller stall fix for $GAMEPAD_FIX_HID_MATCH"

  cat <<'EOF2' | write_file "$GAMEPAD_FIX_HELPER" 0755
#!/bin/sh
# Called by the cec-mote controller stall udev rule with a HID device's sysfs
# path. Waits briefly for hid-input to register the controller battery, then
# makes the attributes whose reads query the controller root-only.
dev="${1:?HID sysfs path required}"
i=0
while [ "$i" -lt 40 ]; do
  for ps in "$dev"/power_supply/*; do
    [ -e "$ps/status" ] || continue
    chmod 0400 "$ps/status" "$ps/capacity" "$ps/uevent" 2>/dev/null
    exit 0
  done
  sleep 0.05
  i=$((i + 1))
done
exit 0
EOF2

  cat <<EOF2 | write_file "$GAMEPAD_FIX_RULE" 0644
# Managed by cec-mote (steamos-cec-bt-wake.sh --gamepad).
# Drop the uaccess tag (added by 70-steam-jupiter-input.rules, applied by
# 73-seat-late.rules) so Steam falls back to the evdev node instead of hidraw.
KERNEL=="hidraw*", KERNELS=="$GAMEPAD_FIX_HID_MATCH.*", TAG-="uaccess"
# Lock the battery attributes. Runs on the parent HID device: on "add" udev
# holds the child input/power_supply events until it finishes, so it is done
# before Steam sees the controller.
# "bind" covers a driver rebind (hid-generic first, then hid-microsoft once that
# module is loaded): the battery is registered anew with default permissions,
# the HID device gets no second "add" and the kernel sends no "add" for the new
# battery. udev only gets to that event after its own blocked battery reads, so
# this is a late safety net; $GAMEPAD_FIX_MODULES avoids the rebind itself.
ACTION=="add|bind", SUBSYSTEM=="hid", KERNEL=="$GAMEPAD_FIX_HID_MATCH.*", RUN+="$GAMEPAD_FIX_HELPER %S%p"
EOF2

  # Same idea as SteamOS's own hid-preload.conf: have the driver loaded before
  # the controller first connects, so the kernel binds it directly instead of
  # binding hid-generic and rebinding a few seconds later.
  cat <<'EOF2' | write_file "$GAMEPAD_FIX_MODULES" 0644
# Managed by cec-mote (steamos-cec-bt-wake.sh --gamepad).
hid_microsoft
EOF2
}

list_gamepad_fix_devices() {
  local dev
  for dev in /sys/bus/hid/devices/"$GAMEPAD_FIX_HID_MATCH".*; do
    [[ -e "$dev" ]] || continue
    readlink -f "$dev"
  done
}

# The rule only acts when a controller connects; bring an already-connected one
# in line too. Steam keeps any hidraw handle it already opened, so the
# controller still needs a reconnect for Steam to switch to evdev.
apply_gamepad_fix_to_connected() {
  local dev node
  while IFS= read -r dev; do
    "$GAMEPAD_FIX_HELPER" "$dev"
    for node in "$dev"/hidraw/hidraw*; do
      [[ -e "$node" ]] || continue
      setfacl -b "/dev/$(basename "$node")" 2>/dev/null || true
    done
  done < <(list_gamepad_fix_devices)
}

restore_gamepad_fix_on_connected() {
  local dev ps node
  while IFS= read -r dev; do
    for ps in "$dev"/power_supply/*; do
      [[ -e "$ps/status" ]] || continue
      chmod 0444 "$ps/status" "$ps/capacity" 2>/dev/null || true
      chmod 0644 "$ps/uevent" 2>/dev/null || true
    done
    for node in "$dev"/hidraw/hidraw*; do
      [[ -e "$node" ]] || continue
      udevadm trigger --action=change "$node" 2>/dev/null || true
    done
  done < <(list_gamepad_fix_devices)
}

read_state_file() {
  local path="$1"
  [[ -r "$path" ]] || return 1
  # shellcheck disable=SC1090
  source "$path"
  STATE_SOURCE="$path"
}

load_any_state_file() {
  STATE_SOURCE=""
  if read_state_file "$CEC_STATE_FILE"; then
    return 0
  fi
  if read_state_file "$BT_STATE_FILE"; then
    return 0
  fi
  if read_state_file "$STATE_FILE"; then
    return 0
  fi
  if read_state_file "$LEGACY_STATE_FILE"; then
    return 0
  fi
  return 1
}

load_cec_state_file() {
  STATE_SOURCE=""
  if read_state_file "$CEC_STATE_FILE"; then
    return 0
  fi
  if read_state_file "$STATE_FILE"; then
    return 0
  fi
  if read_state_file "$LEGACY_STATE_FILE"; then
    return 0
  fi
  return 1
}

load_bt_state_file() {
  STATE_SOURCE=""
  if read_state_file "$BT_STATE_FILE"; then
    return 0
  fi
  if read_state_file "$STATE_FILE"; then
    return 0
  fi
  if read_state_file "$LEGACY_STATE_FILE"; then
    return 0
  fi
  return 1
}

get_service_execstart() {
  local service_path="$1"
  [[ -r "$service_path" ]] || return 1
  sed -n 's/^ExecStart=//p' "$service_path" | head -n1
}

get_service_user() {
  local service_path="$1"
  [[ -r "$service_path" ]] || return 1
  sed -n 's/^User=//p' "$service_path" | head -n1
}

get_service_runtime_uid() {
  local service_path="$1"
  [[ -r "$service_path" ]] || return 1
  sed -nE 's#^Environment=XDG_RUNTIME_DIR=/run/user/([0-9]+)$#\1#p' "$service_path" | head -n1
}

get_wake_service_argument() {
  [[ -r "$CEC_WAKE_SERVICE" ]] || return 1
  sed -nE 's#^ExecStart=.*[[:space:]]wake[[:space:]]+([0-9]+)[[:space:]]*$#\1#p' "$CEC_WAKE_SERVICE" | head -n1
}

configured_bt_ids_from_service() {
  # Prints "helper|vendor:product vendor:product ...".
  local execstart helper targets=""
  local -a ids=()
  execstart="$(get_service_execstart "$BT_WAKE_SERVICE" || true)"
  [[ -n "$execstart" ]] || return 1
  read -r helper execstart <<<"$execstart"
  read -r -a ids <<<"$execstart"
  ((${#ids[@]} >= 2)) || return 1
  while ((${#ids[@]} >= 2)); do
    targets+="${targets:+ }${ids[0]}:${ids[1]}"
    ids=("${ids[@]:2}")
  done
  printf '%s|%s\n' "$helper" "$targets"
}

infer_desktop_context_from_services() {
  [[ -n "$DESKTOP_USER" ]] || DESKTOP_USER="$(get_service_user "$CEC_SLEEP_SERVICE" || true)"
  [[ -n "$DESKTOP_UID" ]] || DESKTOP_UID="$(get_service_runtime_uid "$CEC_SLEEP_SERVICE" || true)"
  if [[ -n "$DESKTOP_USER" && -z "$DESKTOP_UID" ]] && id "$DESKTOP_USER" >/dev/null 2>&1; then
    DESKTOP_UID="$(id -u "$DESKTOP_USER")"
  fi
}

report_file_status() {
  local label="$1" path="$2"
  if [[ -e "$path" ]]; then
    printf 'OK   %s exists: %s\n' "$label" "$path"
    return 0
  fi
  printf 'FAIL %s missing: %s\n' "$label" "$path"
  return 1
}

report_service_installed() {
  local service_name="$1" service_path="$2"
  local failures=0
  if ! report_file_status "$service_name unit" "$service_path"; then
    failures=$((failures + 1))
  fi
  if systemctl is-enabled --quiet "$service_name" 2>/dev/null; then
    printf 'OK   %s enabled\n' "$service_name"
  else
    printf 'FAIL %s not enabled\n' "$service_name"
    failures=$((failures + 1))
  fi
  return "$failures"
}

report_cec_devices() {
  local found=0 dev
  for dev in /dev/cec*; do
    [[ -e "$dev" ]] || continue
    if (( found == 0 )); then
      printf 'OK   Detected CEC device(s):\n'
    fi
    printf '     %s\n' "$dev"
    found=1
  done
  if (( found == 0 )); then
    printf 'FAIL No /dev/cec* devices detected\n'
    return 1
  fi
  return 0
}

report_cecd_inventory() {
  local failures=0 active_state live_integer live_physical

  if [[ -z "$DESKTOP_USER" || -z "$DESKTOP_UID" ]]; then
    printf 'WARN Could not infer the desktop user context; skipping cecd D-Bus checks\n'
    return 0
  fi

  printf 'OK   Desktop user context: %s (UID %s)\n' "$DESKTOP_USER" "$DESKTOP_UID"

  if run_as_desktop_user systemctl --user is-active --quiet cecd.service 2>/dev/null; then
    printf 'OK   cecd.service active in the user manager\n'
  else
    printf 'FAIL cecd.service is not active in the user manager\n'
    failures=$((failures + 1))
  fi

  if run_as_desktop_user busctl --user get-property "$CEC_DEST" "$CEC_OBJECT_PATH" "$CEC_INTERFACE" Active >/dev/null 2>&1; then
    printf 'OK   %s is reachable on the user session bus\n' "$CEC_DEST"
  else
    printf 'FAIL Could not reach the CEC D-Bus object on the user session bus\n'
    failures=$((failures + 1))
  fi

  active_state="$({ run_as_desktop_user busctl --user get-property "$CEC_DEST" "$CEC_OBJECT_PATH" "$CEC_INTERFACE" Active 2>/dev/null | awk 'NR==1 {print $2}'; } || true)"
  if [[ "$active_state" == "true" ]]; then
    printf 'OK   cecd Active property is true\n'
  elif [[ -n "$active_state" ]]; then
    printf 'WARN cecd Active property is %s\n' "$active_state"
  else
    printf 'FAIL Could not read cecd Active property for %s\n' "$CEC_OBJECT_PATH"
    failures=$((failures + 1))
  fi

  live_integer="$(get_cecd_physical_address_integer || true)"
  if [[ -n "$live_integer" ]]; then
    live_physical="$(integer_to_physical "$live_integer")"
    if validate_physical_address "$live_physical"; then
      printf 'OK   cecd PhysicalAddress: %s (%s)\n' "$live_physical" "$live_integer"
    else
      printf 'FAIL cecd PhysicalAddress is unusable: %s (%s)\n' "$live_physical" "$live_integer"
      failures=$((failures + 1))
    fi
  else
    printf 'FAIL Could not read cecd PhysicalAddress for %s\n' "$CEC_OBJECT_PATH"
    failures=$((failures + 1))
  fi

  if [[ -n "${CEC_PHYSICAL_INTEGER:-}" && -n "$live_integer" && "$CEC_PHYSICAL_INTEGER" == "$live_integer" ]]; then
    printf 'OK   Stored CEC physical integer matches cecd\n'
  elif [[ -n "${CEC_PHYSICAL_INTEGER:-}" && -n "$live_integer" ]]; then
    printf 'FAIL Stored CEC physical integer (%s) does not match cecd (%s)\n' "$CEC_PHYSICAL_INTEGER" "$live_integer"
    failures=$((failures + 1))
  fi

  return "$failures"
}

report_cec_state_inventory() {
  local failures=0 wake_argument

  if load_cec_state_file; then
    printf 'OK   State file loaded: %s\n' "$STATE_SOURCE"
    if [[ "$STATE_SOURCE" == "$LEGACY_STATE_FILE" || "$STATE_SOURCE" == "$STATE_FILE" ]]; then
      printf 'WARN Using legacy state path; re-run --install to migrate state into %s\n' "$CEC_STATE_FILE"
    fi
  else
    printf 'WARN State file missing from %s, %s, and %s\n' "$CEC_STATE_FILE" "$STATE_FILE" "$LEGACY_STATE_FILE"
    return 0
  fi

  if [[ "${CONFIG_VERSION:-0}" != "$EXPECTED_CONFIG_VERSION" ]]; then
    printf 'WARN Config version is %s, expected %s\n' "${CONFIG_VERSION:-unknown}" "$EXPECTED_CONFIG_VERSION"
  fi

  if validate_physical_address "${CEC_PHYSICAL_ADDRESS:-}"; then
    printf 'OK   Stored CEC physical address: %s\n' "$CEC_PHYSICAL_ADDRESS"
  else
    printf 'FAIL Invalid stored CEC physical address: %s\n' "${CEC_PHYSICAL_ADDRESS:-missing}"
    failures=$((failures + 1))
  fi

  if ! validate_physical_integer "${CEC_PHYSICAL_INTEGER:-}"; then
    if [[ "${CEC_PHYSICAL_INTEGER:-}" =~ ^[0-9]+$ ]] && (( CEC_PHYSICAL_INTEGER > 65535 )); then
      printf 'FAIL This installation was created by a version with the old CEC address conversion bug. Re-run --install to repair it.\n'
    else
      printf 'FAIL Invalid stored CEC physical address integer: %s\n' "${CEC_PHYSICAL_INTEGER:-missing}"
    fi
    failures=$((failures + 1))
  else
    printf 'OK   Stored CEC physical integer: %s\n' "$CEC_PHYSICAL_INTEGER"
  fi

  if [[ -n "${CEC_DEVICE:-}" ]]; then
    printf 'OK   Stored CEC device: %s\n' "$CEC_DEVICE"
  fi

  wake_argument="$(get_wake_service_argument || true)"
  if [[ -n "$wake_argument" ]]; then
    printf 'OK   cec-wake.service SetActiveSource argument: %s\n' "$wake_argument"
  else
    printf 'FAIL Could not parse the wake helper argument from %s\n' "$CEC_WAKE_SERVICE"
    failures=$((failures + 1))
  fi

  if [[ -n "${CEC_PHYSICAL_INTEGER:-}" && -n "$wake_argument" && "$CEC_PHYSICAL_INTEGER" == "$wake_argument" ]]; then
    printf 'OK   Wake service argument matches the stored CEC physical integer\n'
  elif [[ -n "${CEC_PHYSICAL_INTEGER:-}" && -n "$wake_argument" ]]; then
    printf 'FAIL Wake service argument (%s) does not match the stored CEC physical integer (%s)\n' "$wake_argument" "$CEC_PHYSICAL_INTEGER"
    failures=$((failures + 1))
  fi

  return "$failures"
}

report_bt_state_inventory() {
  local failures=0

  if load_bt_state_file; then
    printf 'OK   State file loaded: %s\n' "$STATE_SOURCE"
    if [[ "$STATE_SOURCE" == "$LEGACY_STATE_FILE" || "$STATE_SOURCE" == "$STATE_FILE" ]]; then
      printf 'WARN Using legacy state path; re-run --install to migrate state into %s\n' "$BT_STATE_FILE"
    fi
  else
    printf 'WARN State file missing from %s, %s, and %s\n' "$BT_STATE_FILE" "$STATE_FILE" "$LEGACY_STATE_FILE"
    return 0
  fi

  if [[ "${CONFIG_VERSION:-0}" != "$EXPECTED_CONFIG_VERSION" ]]; then
    printf 'WARN Config version is %s, expected %s\n' "${CONFIG_VERSION:-unknown}" "$EXPECTED_CONFIG_VERSION"
  fi

  if [[ -n "${BT_VENDOR:-}" && -n "${BT_PRODUCT:-}" ]]; then
    printf 'OK   Stored Bluetooth wake target: %s\n' "${BT_WAKE_TARGETS:-$BT_VENDOR:$BT_PRODUCT}"
  else
    printf 'FAIL Stored Bluetooth wake target missing\n'
    failures=$((failures + 1))
  fi

  return "$failures"
}

report_bt_hardware_inventory() {
  local configured vendor product helper matched=0 dev wake failures=0
  local path class subclass protocol manufacturer name
  local candidates=()

  mapfile -t candidates < <(list_bt_candidates)
  if ((${#candidates[@]} > 0)); then
    printf 'OK   Detected Bluetooth HCI controller USB parent(s):\n'
    for configured in "${candidates[@]}"; do
      IFS='|' read -r path vendor product class subclass protocol manufacturer name <<<"$configured"
      printf '     %s  %s:%s  %s %s\n' "$path" "$vendor" "$product" "$manufacturer" "$name"
    done
  else
    printf 'FAIL No Bluetooth HCI controller with a USB parent was detected\n'
    return 1
  fi

  local targets target any_matched=0
  configured="$(configured_bt_ids_from_service || true)"
  if [[ -n "$configured" ]]; then
    IFS='|' read -r helper targets <<<"$configured"
    printf 'OK   Configured Bluetooth wake target: %s\n' "${targets// /, }"
    printf 'OK   bt-wakeup helper path: %s\n' "$helper"
  elif [[ -n "${BT_VENDOR:-}" && -n "${BT_PRODUCT:-}" ]]; then
    targets="${BT_WAKE_TARGETS:-$BT_VENDOR:$BT_PRODUCT}"
    printf 'OK   Stored Bluetooth wake target: %s\n' "${targets// /, }"
  else
    printf 'WARN No configured Bluetooth vendor/product IDs were found\n'
    return 0
  fi

  for target in $targets; do
    vendor="${target%%:*}"
    product="${target##*:}"
    matched=0
    for dev in /sys/bus/usb/devices/*; do
      [[ -f "$dev/idVendor" && -f "$dev/idProduct" ]] || continue
      [[ "$(basename "$dev")" == *:* ]] && continue
      [[ "$(<"$dev/idVendor")" == "$vendor" && "$(<"$dev/idProduct")" == "$product" ]] || continue
      matched=1
      any_matched=1
      wake="$(cat "$dev/power/wakeup" 2>/dev/null || echo unavailable)"
      if [[ "$wake" == "enabled" ]]; then
        printf 'OK   %s (%s:%s) wakeup enabled\n' "$(basename "$dev")" "$vendor" "$product"
      else
        printf 'FAIL %s (%s:%s) wakeup is %s\n' "$(basename "$dev")" "$vendor" "$product" "$wake"
        failures=$((failures + 1))
      fi
    done
    (( matched == 1 )) || printf 'WARN Bluetooth device %s:%s not plugged in\n' "$vendor" "$product"
  done

  if (( any_matched == 0 )); then
    printf 'FAIL None of the configured Bluetooth devices were found: %s\n' "$targets"
    failures=$((failures + 1))
  fi

  # An adapter that is present but not configured cannot wake the system.
  for configured in "${candidates[@]}"; do
    IFS='|' read -r path vendor product class subclass protocol manufacturer name <<<"$configured"
    if [[ " $targets " != *" $vendor:$product "* ]]; then
      printf 'FAIL Bluetooth adapter %s (%s:%s) has no wake configured; re-run --install --bluetooth\n' "$path" "$vendor" "$product"
      failures=$((failures + 1))
    fi
  done

  return "$failures"
}

keep_list_covers_path() {
  local path="$1"
  [[ -r "$ATOMIC_UPDATE_KEEP_FILE" ]] || return 1
  grep -Fqx "$path" "$ATOMIC_UPDATE_KEEP_FILE"
}

verify_atomic_keep_list() {
  local component="$1"
  local failures=0 path
  local required_paths=()
  local installed_paths=()
  mapfile -t required_paths < <(atomic_keep_paths_for_component "$component")

  if [[ -r "$ATOMIC_UPDATE_KEEP_FILE" ]]; then
    printf 'OK   Atomic-update keep-list exists: %s\n' "$ATOMIC_UPDATE_KEEP_FILE"
  else
    printf 'FAIL Atomic-update keep-list missing: %s\n' "$ATOMIC_UPDATE_KEEP_FILE"
    return 1
  fi

  for path in "${required_paths[@]}"; do
    if keep_list_covers_path "$path"; then
      printf 'OK   Keep-list preserves %s\n' "$path"
    else
      printf 'FAIL Keep-list missing %s\n' "$path"
      failures=$((failures + 1))
    fi
  done

  case "$component" in
    cec)
      installed_paths=("$CEC_SLEEP_SERVICE" "$CEC_WAKE_SERVICE" "$CEC_STREAM_WATCH_SERVICE" "$CEC_STARTUP_SERVICE" "$ATOMIC_UPDATE_KEEP_FILE")
      ;;
    bluetooth)
      installed_paths=("$BT_WAKE_SERVICE" "$BT_WAKE_RULE" "$MTK_RULE" "$ATOMIC_UPDATE_KEEP_FILE")
      ;;
    gamepad)
      installed_paths=("$GAMEPAD_FIX_RULE" "$GAMEPAD_FIX_MODULES" "$ATOMIC_UPDATE_KEEP_FILE")
      ;;
    *)
      installed_paths=("$CEC_SLEEP_SERVICE" "$CEC_WAKE_SERVICE" "$CEC_STREAM_WATCH_SERVICE" "$CEC_STARTUP_SERVICE" "$BT_WAKE_SERVICE" "$BT_WAKE_RULE" "$MTK_RULE" "$GAMEPAD_FIX_RULE" "$GAMEPAD_FIX_MODULES" "$ATOMIC_UPDATE_KEEP_FILE")
      ;;
  esac

  for path in "${installed_paths[@]}"; do
    if [[ -e "$path" ]]; then
      if keep_list_covers_path "$path"; then
        printf 'OK   Keep-list covers installed path %s\n' "$path"
      else
        printf 'FAIL Keep-list does not cover installed path %s\n' "$path"
        failures=$((failures + 1))
      fi
    fi
  done

  if [[ -e "$LEGACY_STATE_FILE" ]]; then
    if keep_list_covers_path "$LEGACY_STATE_FILE"; then
      printf 'OK   Keep-list covers legacy path %s\n' "$LEGACY_STATE_FILE"
    else
      printf 'FAIL Keep-list does not cover legacy path %s\n' "$LEGACY_STATE_FILE"
      failures=$((failures + 1))
    fi
  fi

  if [[ -d "$LEGACY_HELPER_DIR" ]]; then
    if keep_list_covers_path "$LEGACY_HELPER_DIR/**"; then
      printf 'OK   Keep-list covers legacy directory %s/**\n' "$LEGACY_HELPER_DIR"
    else
      printf 'FAIL Keep-list does not cover legacy directory %s/**\n' "$LEGACY_HELPER_DIR"
      failures=$((failures + 1))
    fi
  fi

  return "$failures"
}

report_holo_sync_var_status() {
  local output rc=0 path matched=0
  local project_paths=(
    "$CEC_SLEEP_SERVICE"
    "$CEC_WAKE_SERVICE"
    "$CEC_STREAM_WATCH_SERVICE"
    "$CEC_STARTUP_SERVICE"
    "$BT_WAKE_SERVICE"
    "$BT_WAKE_RULE"
    "$MTK_RULE"
    "$GAMEPAD_FIX_RULE"
    "$GAMEPAD_FIX_MODULES"
    "$ATOMIC_UPDATE_KEEP_FILE"
    "$LEGACY_STATE_FILE"
    "$LEGACY_HELPER_DIR"
    "$CEC_STATE_FILE"
    "$BT_STATE_FILE"
    "$STATE_FILE"
    "$CEC_HELPER"
    "$BT_HELPER"
    "$GAMEPAD_FIX_HELPER"
  )

  if [[ ! -x /usr/lib/holo/holo-sync-var ]]; then
    printf 'WARN /usr/lib/holo/holo-sync-var not available; skipped SteamOS update dry-run\n'
    return 0
  fi

  output="$(/usr/lib/holo/holo-sync-var --dry-run all 2>&1)" || rc=$?
  if (( rc != 0 )); then
    printf 'WARN /usr/lib/holo/holo-sync-var --dry-run all failed with exit code %d\n' "$rc"
    return 0
  fi

  for path in "${project_paths[@]}"; do
    if grep -Fq "$path" <<<"$output"; then
      if (( matched == 0 )); then
        printf 'WARN SteamOS dry-run reported project paths that may be discarded by the next update:\n'
      fi
      printf '     %s\n' "$path"
      matched=1
    fi
  done

  if (( matched == 0 )); then
    printf 'OK   SteamOS dry-run did not report project-managed paths as discard candidates\n'
  fi
}

cec_files_exist() {
  local path
  for path in "$CEC_SLEEP_SERVICE" "$CEC_WAKE_SERVICE" "$CEC_STREAM_WATCH_SERVICE" "$CEC_STARTUP_SERVICE" "$CEC_HELPER" "$CEC_STATE_FILE" "$LEGACY_CEC_HELPER" "$STATE_FILE" "$LEGACY_STATE_FILE"; do
    [[ -e "$path" ]] && return 0
  done
  return 1
}

bluetooth_files_exist() {
  local path
  for path in "$BT_WAKE_SERVICE" "$BT_WAKE_RULE" "$MTK_RULE" "$BT_HELPER" "$BT_STATE_FILE" "$LEGACY_BT_HELPER" "$STATE_FILE" "$LEGACY_STATE_FILE"; do
    [[ -e "$path" ]] && return 0
  done
  return 1
}

gamepad_fix_files_exist() {
  [[ -e "$GAMEPAD_FIX_RULE" || -e "$GAMEPAD_FIX_HELPER" || -e "$GAMEPAD_FIX_MODULES" ]]
}

managed_files_exist() {
  cec_files_exist || bluetooth_files_exist || gamepad_fix_files_exist
}

refresh_managed_layout() {
  if managed_files_exist; then
    write_atomic_update_keep_list
  else
    remove_atomic_update_keep_list
  fi
  rmdir "$VAR_LIB_DIR" 2>/dev/null || true
  rmdir "$LEGACY_HELPER_DIR" 2>/dev/null || true
  systemctl daemon-reload
  udevadm control --reload-rules 2>/dev/null || true
}

verify_cec() {
  local failures=0 state_rc service_rc cecd_rc keep_rc partial_damage=0

  DESKTOP_USER=""
  DESKTOP_UID=""
  STATE_SOURCE=""
  CEC_PHYSICAL_ADDRESS="${CEC_PHYSICAL_ADDRESS:-}"
  CEC_PHYSICAL_INTEGER="${CEC_PHYSICAL_INTEGER:-}"

  load_cec_state_file || true
  infer_desktop_context_from_services
  if [[ -n "${CEC_DEVICE:-}" ]]; then
    configure_cec_device
  fi

  printf '\nLayout\n------\n'
  if [[ -d "$VAR_LIB_DIR" ]]; then
    printf 'OK   Persistent data directory exists: %s\n' "$VAR_LIB_DIR"
  else
    printf 'FAIL Persistent data directory missing: %s\n' "$VAR_LIB_DIR"
    failures=$((failures + 1))
  fi

  if report_file_status "CEC helper" "$CEC_HELPER"; then :; else failures=$((failures + 1)); partial_damage=1; fi

  if [[ -e "$LEGACY_CEC_HELPER" || -e "$LEGACY_STATE_FILE" ]]; then
    printf 'WARN Legacy /etc install paths still exist. Re-running --install migrates the active layout to %s.\n' "$VAR_LIB_DIR"
  fi

  if [[ -e "$STATE_FILE" ]]; then
    printf 'WARN Legacy combined state path still exists: %s\n' "$STATE_FILE"
  fi

  printf '\nCEC\n---\n'
  if report_cec_devices; then :; else failures=$((failures + 1)); fi
  report_cec_state_inventory
  state_rc=$?
  failures=$((failures + state_rc))
  (( state_rc > 0 )) && partial_damage=1

  report_service_installed cec-sleep.service "$CEC_SLEEP_SERVICE"
  service_rc=$?
  failures=$((failures + service_rc))
  (( service_rc > 0 )) && partial_damage=1

  report_service_installed cec-wake.service "$CEC_WAKE_SERVICE"
  service_rc=$?
  failures=$((failures + service_rc))
  (( service_rc > 0 )) && partial_damage=1

  report_service_installed cec-stream-watch.service "$CEC_STREAM_WATCH_SERVICE"
  service_rc=$?
  failures=$((failures + service_rc))
  (( service_rc > 0 )) && partial_damage=1

  report_service_installed cec-startup.service "$CEC_STARTUP_SERVICE"
  service_rc=$?
  failures=$((failures + service_rc))
  (( service_rc > 0 )) && partial_damage=1

  report_cecd_inventory
  cecd_rc=$?
  failures=$((failures + cecd_rc))

  printf '\nSteamOS atomic updates\n----------------------\n'
  verify_atomic_keep_list cec
  keep_rc=$?
  failures=$((failures + keep_rc))
  report_holo_sync_var_status

  if [[ -z "$STATE_SOURCE" ]] && cec_files_exist; then
    partial_damage=1
    printf 'WARN Recoverable partial-install damage detected: project files exist but the CEC state file is missing. Re-run --install --cec to regenerate %s.\n' "$CEC_STATE_FILE"
  fi

  if (( partial_damage == 1 )); then
    printf 'WARN Recoverable partial-install damage was detected. Re-running --install --cec should repair missing project-managed files.\n'
  fi

  printf '\n'
  if (( failures == 0 )); then
    printf 'Verification passed.\n'
  else
    printf 'Verification found %d problem(s).\n' "$failures"
    return 1
  fi
}

verify_bluetooth() {
  local failures=0 state_rc service_rc bt_rc keep_rc partial_damage=0

  STATE_SOURCE=""
  BT_VENDOR="${BT_VENDOR:-}"
  BT_PRODUCT="${BT_PRODUCT:-}"

  load_bt_state_file || true

  printf '\nLayout\n------\n'
  if [[ -d "$VAR_LIB_DIR" ]]; then
    printf 'OK   Persistent data directory exists: %s\n' "$VAR_LIB_DIR"
  else
    printf 'FAIL Persistent data directory missing: %s\n' "$VAR_LIB_DIR"
    failures=$((failures + 1))
  fi

  if report_file_status "Bluetooth helper" "$BT_HELPER"; then :; else failures=$((failures + 1)); partial_damage=1; fi

  if [[ -e "$LEGACY_BT_HELPER" || -e "$LEGACY_STATE_FILE" ]]; then
    printf 'WARN Legacy /etc install paths still exist. Re-running --install migrates the active layout to %s.\n' "$VAR_LIB_DIR"
  fi

  if [[ -e "$STATE_FILE" ]]; then
    printf 'WARN Legacy combined state path still exists: %s\n' "$STATE_FILE"
  fi

  printf '\nBluetooth wake\n--------------\n'
  report_bt_state_inventory
  state_rc=$?
  failures=$((failures + state_rc))
  (( state_rc > 0 )) && partial_damage=1

  report_service_installed bt-wakeup.service "$BT_WAKE_SERVICE"
  service_rc=$?
  failures=$((failures + service_rc))
  (( service_rc > 0 )) && partial_damage=1

  if report_file_status "Bluetooth udev rule" "$BT_WAKE_RULE"; then :; else failures=$((failures + 1)); partial_damage=1; fi
  if [[ -e "$MTK_RULE" ]]; then
    printf 'OK   Optional MediaTek rule exists: %s\n' "$MTK_RULE"
  else
    printf 'WARN Optional MediaTek rule not installed\n'
  fi

  report_bt_hardware_inventory
  bt_rc=$?
  failures=$((failures + bt_rc))

  printf '\nSteamOS atomic updates\n----------------------\n'
  verify_atomic_keep_list bluetooth
  keep_rc=$?
  failures=$((failures + keep_rc))
  report_holo_sync_var_status

  if [[ -z "$STATE_SOURCE" ]] && bluetooth_files_exist; then
    partial_damage=1
    printf 'WARN Recoverable partial-install damage detected: project files exist but the Bluetooth state file is missing. Re-run --install --bluetooth to regenerate %s.\n' "$BT_STATE_FILE"
  fi

  if (( partial_damage == 1 )); then
    printf 'WARN Recoverable partial-install damage was detected. Re-running --install --bluetooth should repair missing project-managed files.\n'
  fi

  printf '\n'
  if (( failures == 0 )); then
    printf 'Verification passed.\n'
  else
    printf 'Verification found %d problem(s).\n' "$failures"
    return 1
  fi
}

verify() {
  local rc=0
  verify_cec || rc=1
  verify_bluetooth || rc=1
  return "$rc"
}

report_gamepad_fix_devices() {
  local dev node ps found=0

  while IFS= read -r dev; do
    found=1
    printf 'OK   Matching controller connected: %s\n' "$(basename "$dev")"
    for node in "$dev"/hidraw/hidraw*; do
      [[ -e "$node" ]] || continue
      node="/dev/$(basename "$node")"
      # A trailing "+" on the mode string means an ACL still grants access.
      if [[ "$(ls -ld "$node" 2>/dev/null | cut -c11)" == "+" ]]; then
        printf 'WARN %s is still user-accessible; reconnect the controller to apply the fix\n' "$node"
      else
        printf 'OK   %s is root-only\n' "$node"
      fi
    done
    for ps in "$dev"/power_supply/*; do
      [[ -e "$ps/status" ]] || continue
      if [[ "$(stat -c %a "$ps/uevent" 2>/dev/null)" == "400" ]]; then
        printf 'OK   Battery attributes locked: %s\n' "$(basename "$ps")"
      else
        printf 'WARN Battery attributes of %s are still user-readable; reconnect the controller to apply the fix\n' "$(basename "$ps")"
      fi
    done
  done < <(list_gamepad_fix_devices)

  if (( found == 0 )); then
    printf 'OK   No matching Bluetooth controller is connected right now\n'
  fi
}

verify_gamepad_fix() {
  local failures=0 keep_rc

  printf '\nBluetooth controller stall fix\n------------------------------\n'
  if ! gamepad_fix_files_exist; then
    printf 'FAIL Controller stall fix rule missing: %s\n' "$GAMEPAD_FIX_RULE"
    printf '\nVerification found 1 problem(s).\n'
    return 1
  fi

  if report_file_status "Controller stall fix rule" "$GAMEPAD_FIX_RULE"; then
    if ! grep -Fq "$GAMEPAD_FIX_HELPER" "$GAMEPAD_FIX_RULE"; then
      printf 'FAIL Controller stall fix rule does not match the helper path %s\n' "$GAMEPAD_FIX_HELPER"
      failures=$((failures + 1))
    fi
    if ! grep -Fq 'ACTION=="add|bind"' "$GAMEPAD_FIX_RULE"; then
      printf 'FAIL Controller stall fix rule is outdated (no battery re-lock on driver rebind); reinstall to update it\n'
      failures=$((failures + 1))
    fi
  else
    failures=$((failures + 1))
  fi

  if [[ -r "$GAMEPAD_FIX_MODULES" ]]; then
    printf 'OK   hid-microsoft preload exists: %s\n' "$GAMEPAD_FIX_MODULES"
  else
    printf 'FAIL hid-microsoft preload missing: %s (reinstall to add it)\n' "$GAMEPAD_FIX_MODULES"
    failures=$((failures + 1))
  fi

  if [[ -x "$GAMEPAD_FIX_HELPER" ]]; then
    printf 'OK   Controller stall fix helper exists: %s\n' "$GAMEPAD_FIX_HELPER"
  else
    printf 'FAIL Controller stall fix helper missing: %s\n' "$GAMEPAD_FIX_HELPER"
    failures=$((failures + 1))
  fi

  report_gamepad_fix_devices

  printf '\nSteamOS atomic updates\n----------------------\n'
  verify_atomic_keep_list gamepad
  keep_rc=$?
  failures=$((failures + keep_rc))
  report_holo_sync_var_status

  printf '\n'
  if (( failures == 0 )); then
    printf 'Verification passed.\n'
  else
    printf 'Verification found %d problem(s).\n' "$failures"
    return 1
  fi
}

uninstall_cec_setup() {
  log "Disabling CEC sleep/wake services"
  systemctl disable --now cec-sleep.service cec-wake.service cec-stream-watch.service cec-startup.service 2>/dev/null || true
  rm -f "$CEC_SLEEP_SERVICE" "$CEC_WAKE_SERVICE" "$CEC_STREAM_WATCH_SERVICE" "$CEC_STARTUP_SERVICE" "$CEC_HELPER" "$CEC_STATE_FILE" "$CEC_WAKE_POLICY_FILE" "$LEGACY_CEC_HELPER"
  refresh_managed_layout
  log "Removed CEC sleep/wake configuration installed by this script"
}

uninstall_bluetooth_setup() {
  log "Disabling Bluetooth wake service"
  systemctl disable --now bt-wakeup.service 2>/dev/null || true
  rm -f "$BT_WAKE_SERVICE" "$BT_WAKE_RULE" "$MTK_RULE" "$BT_HELPER" "$BT_STATE_FILE" "$LEGACY_BT_HELPER"
  refresh_managed_layout
  log "Removed Bluetooth wake configuration installed by this script"
}

uninstall_gamepad_fix_setup() {
  log "Removing the Bluetooth controller stall fix"
  rm -f "$GAMEPAD_FIX_RULE" "$GAMEPAD_FIX_HELPER" "$GAMEPAD_FIX_MODULES"
  refresh_managed_layout
  restore_gamepad_fix_on_connected
  log "Removed the controller stall fix installed by this script"
}

uninstall_all() {
  log "Disabling installed services"
  systemctl disable --now cec-sleep.service cec-wake.service cec-stream-watch.service cec-startup.service bt-wakeup.service 2>/dev/null || true
  rm -f "$CEC_SLEEP_SERVICE" "$CEC_WAKE_SERVICE" "$CEC_STREAM_WATCH_SERVICE" "$CEC_STARTUP_SERVICE" "$BT_WAKE_SERVICE" \
    "$BT_WAKE_RULE" "$MTK_RULE" "$GAMEPAD_FIX_RULE" "$GAMEPAD_FIX_MODULES" "$CEC_STATE_FILE" "$BT_STATE_FILE" "$CEC_WAKE_POLICY_FILE" "$STATE_FILE" "$LEGACY_STATE_FILE" \
    "$CEC_HELPER" "$BT_HELPER" "$GAMEPAD_FIX_HELPER" "$LEGACY_CEC_HELPER" "$LEGACY_BT_HELPER"
  refresh_managed_layout
  restore_gamepad_fix_on_connected
  log "Removed CEC and Bluetooth wake configuration installed by this script"
}

install_cec_setup() {
  command_exists systemctl || die "systemd is required."
  command_exists gdbus || die "gdbus is required."
  command_exists udevadm || die "udevadm is required."
  command_exists busctl || die "busctl is required."
  command_exists runuser || die "runuser is required."

  migrate_legacy_layout
  DESKTOP_USER="$(detect_desktop_user)"
  DESKTOP_UID="$(id -u "$DESKTOP_USER")"
  detect_cec_physical_address

  cat <<SUMMARY

Detected CEC configuration:
  Desktop user:       $DESKTOP_USER (UID $DESKTOP_UID)
  CEC device:         $CEC_DEVICE
  CEC D-Bus path:     $CEC_OBJECT_PATH
  Physical address:   $CEC_PHYSICAL_ADDRESS_DETECTED
  Active-source value:$CEC_PHYSICAL_INTEGER_DETECTED
  Persistent layout:  $VAR_LIB_DIR
SUMMARY

  confirm "Install this CEC configuration?" || die "Cancelled."

  write_atomic_update_keep_list
  install_cec "$DESKTOP_USER" "$DESKTOP_UID" "$CEC_PHYSICAL_ADDRESS_DETECTED" "$CEC_PHYSICAL_INTEGER_DETECTED"

  log "Reloading systemd and udev rules"
  systemctl daemon-reload
  udevadm control --reload-rules

  systemctl enable cec-sleep.service cec-wake.service cec-stream-watch.service cec-startup.service

  log "CEC installation complete"
  if ! verify_cec; then
    warn "CEC installation files were written, but verification failed."
    exit 1
  fi
}

install_bluetooth_setup() {
  command_exists systemctl || die "systemd is required."
  command_exists udevadm || die "udevadm is required."

  migrate_legacy_layout
  select_bt_device

  cat <<SUMMARY

Detected Bluetooth configuration:
  Bluetooth USB:      $BT_PATH (${BT_TARGETS[*]})
  Bluetooth name:     ${BT_MANUFACTURER:-} ${BT_NAME:-}
  Persistent layout:  $VAR_LIB_DIR
SUMMARY

  confirm "Install this Bluetooth configuration?" || die "Cancelled."

  write_atomic_update_keep_list
  install_bt

  log "Reloading systemd and udev rules"
  systemctl daemon-reload
  udevadm control --reload-rules
  udevadm trigger --subsystem-match=usb --action=add || true

  systemctl enable bt-wakeup.service
  systemctl restart bt-wakeup.service

  log "Bluetooth installation complete"
  if ! verify_bluetooth; then
    warn "Bluetooth installation files were written, but verification failed."
    exit 1
  fi
}

install_gamepad_fix_setup() {
  command_exists udevadm || die "udevadm is required."

  cat <<SUMMARY

Bluetooth controller stall fix:
  Matches:            Bluetooth HID $GAMEPAD_FIX_HID_MATCH (controllers posing as an Xbox Wireless Controller)
  udev rule:          $GAMEPAD_FIX_RULE
  Helper:             $GAMEPAD_FIX_HELPER
  Module preload:     $GAMEPAD_FIX_MODULES
SUMMARY

  confirm "Install the controller stall fix?" || die "Cancelled."

  write_atomic_update_keep_list
  install_gamepad_fix

  log "Reloading udev rules"
  udevadm control --reload-rules
  modprobe hid_microsoft 2>/dev/null || warn "Could not load hid_microsoft now; it will be loaded on the next boot"
  apply_gamepad_fix_to_connected

  log "Controller stall fix installation complete; reconnect the controller so Steam reopens it"
  if ! verify_gamepad_fix; then
    warn "Controller stall fix files were written, but verification failed."
    exit 1
  fi
}

main() {
  parse_args "$@"
  require_root
  configure_cec_device

  case "$MODE:$COMPONENT" in
    uninstall:cec)
      uninstall_cec_setup
      exit 0
      ;;
    uninstall:bluetooth)
      uninstall_bluetooth_setup
      exit 0
      ;;
    uninstall:gamepad)
      uninstall_gamepad_fix_setup
      exit 0
      ;;
    uninstall:*)
      uninstall_all
      exit 0
      ;;
    verify:cec)
      verify_cec
      exit $?
      ;;
    verify:bluetooth)
      verify_bluetooth
      exit $?
      ;;
    verify:gamepad)
      verify_gamepad_fix
      exit $?
      ;;
    verify:*)
      verify
      exit $?
      ;;
    install:cec)
      install_cec_setup
      exit 0
      ;;
    install:bluetooth)
      install_bluetooth_setup
      exit 0
      ;;
    install:gamepad)
      install_gamepad_fix_setup
      exit 0
      ;;
  esac

  command_exists systemctl || die "systemd is required."
  command_exists gdbus || die "gdbus is required."
  command_exists udevadm || die "udevadm is required."
  command_exists busctl || die "busctl is required."
  command_exists runuser || die "runuser is required."

  migrate_legacy_layout
  DESKTOP_USER="$(detect_desktop_user)"
  DESKTOP_UID="$(id -u "$DESKTOP_USER")"
  detect_cec_physical_address
  select_bt_device

  cat <<SUMMARY

Detected configuration:
  Desktop user:       $DESKTOP_USER (UID $DESKTOP_UID)
  CEC device:         $CEC_DEVICE
  CEC D-Bus path:     $CEC_OBJECT_PATH
  Physical address:   $CEC_PHYSICAL_ADDRESS_DETECTED
  Active-source value:$CEC_PHYSICAL_INTEGER_DETECTED
  Bluetooth USB:      $BT_PATH (${BT_TARGETS[*]})
  Bluetooth name:     ${BT_MANUFACTURER:-} ${BT_NAME:-}
  Persistent layout:  $VAR_LIB_DIR
SUMMARY

  confirm "Install this configuration?" || die "Cancelled."

  write_atomic_update_keep_list
  install_cec "$DESKTOP_USER" "$DESKTOP_UID" "$CEC_PHYSICAL_ADDRESS_DETECTED" "$CEC_PHYSICAL_INTEGER_DETECTED"
  install_bt

  log "Reloading systemd and udev rules"
  systemctl daemon-reload
  udevadm control --reload-rules
  udevadm trigger --subsystem-match=usb --action=add || true

  systemctl enable cec-sleep.service cec-wake.service cec-stream-watch.service cec-startup.service bt-wakeup.service
  systemctl restart bt-wakeup.service

  log "Installation complete"
  if ! verify; then
    warn "Installation files were written, but verification failed."
    exit 1
  fi

  cat <<'NEXT'

Test from Game Mode after a full reboot:
  1. Put the PC to sleep and confirm the TV enters standby.
  2. Wake with a Bluetooth controller, keyboard, or mouse.
  3. Confirm the TV powers on and switches to the correct HDMI input.

Useful commands:
  sudo ./steamos-cec-bt-wake.sh --verify
  sudo ./steamos-cec-bt-wake.sh --uninstall
NEXT
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
