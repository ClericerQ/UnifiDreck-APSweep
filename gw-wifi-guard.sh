#!/bin/sh
# gw-wifi-guard.sh
# Disables WiFi (stops beaconing) when the gateway is unreachable, re-enables
# it when connectivity returns, and reboots the AP after a long outage.
# POSIX sh / BusyBox — UniFi U6/U7+ (OpenWrt-derived firmware).

# ------------------------------ CONFIG --------------------------------------
GATEWAY=""              # target host; empty = auto-detect default route
PING_COUNT=3            # pings sent per check
PING_TIMEOUT=2          # per-check deadline in seconds (busybox ping -W)
CHECK_INTERVAL=15       # seconds between checks (loop cadence)
FAIL_THRESHOLD=4        # consecutive failed checks -> disable WiFi
REBOOT_AFTER_SEC=3600   # total unreachable time before self-reboot (1h)

LOCK_DIR="/tmp/gw-wifi-guard.lock"
LOG_TAG="gw-wifi-guard"
# ----------------------------------------------------------------------------

# derived: how many consecutive fails equal REBOOT_AFTER_SEC
REBOOT_THRESHOLD=$(( REBOOT_AFTER_SEC / CHECK_INTERVAL ))

log() { logger -t "$LOG_TAG" "$*" 2>/dev/null; echo "$(date '+%F %T') $*"; }

# --- single instance guard (atomic mkdir) -----------------------------------
acquire_lock() {
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        # stale lock if the recorded pid is gone
        oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
        if [ -n "$oldpid" ] && [ ! -d "/proc/$oldpid" ]; then
            rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR" 2>/dev/null || exit 0
        else
            exit 0   # another instance is running
        fi
    fi
    echo "$$" > "$LOCK_DIR/pid"
    trap 'rm -rf "$LOCK_DIR"' INT TERM EXIT
}

# --- core helpers -----------------------------------------------------------
get_gateway() {
    [ -n "$GATEWAY" ] && { echo "$GATEWAY"; return; }
    ip route 2>/dev/null | awk '/^default/{print $3; exit}'
}

# list only WLAN vap interfaces (physical phy is ignored, as requested)
wifi_ifaces() {
    iw dev 2>/dev/null | awk '$1=="Interface"{print $2}'
}

is_gateway_reachable() {
    gw=$(get_gateway)
    [ -z "$gw" ] && return 1
    ping -q -c "$PING_COUNT" -W "$PING_TIMEOUT" "$gw" >/dev/null 2>&1
}

# active = at least one wlan vap is administratively UP
is_wifi_active() {
    for i in $(wifi_ifaces); do
        if ifconfig "$i" 2>/dev/null | grep -q "UP"; then
            return 0
        fi
    done
    return 1
}

disable_wifi() {
    is_wifi_active || return 0          # already down, nothing to do
    log "Gateway unreachable -> disabling WiFi"
    for i in $(wifi_ifaces); do
        ifconfig "$i" down 2>/dev/null
    done
}

enable_wifi() {
    is_wifi_active && return 0          # already up, keep it running
    log "Gateway reachable -> re-enabling WiFi"
    # full re-init so hostapd/beaconing comes back exactly as configured
    syswrapper.sh apply-config >/dev/null 2>&1
}

do_reboot() {
    log "No connectivity for ${REBOOT_AFTER_SEC}s -> rebooting AP"
    sync
    reboot
}

# ------------------------------ MAIN LOOP -----------------------------------
acquire_lock
log "started (gw=$(get_gateway) fail_thr=$FAIL_THRESHOLD reboot_thr=$REBOOT_THRESHOLD)"

fail=0
while true; do
    if is_gateway_reachable; then
        [ "$fail" -gt 0 ] && log "gateway back after $fail failed checks"
        fail=0
        enable_wifi
    else
        fail=$(( fail + 1 ))
        log "gateway check failed ($fail)"
        [ "$fail" -ge "$FAIL_THRESHOLD" ]  && disable_wifi
        [ "$fail" -ge "$REBOOT_THRESHOLD" ] && do_reboot
    fi
    sleep "$CHECK_INTERVAL"
done
