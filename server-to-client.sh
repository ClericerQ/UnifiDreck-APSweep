#!/bin/bash
# server-to-client.sh
# Fleet provisioner for gw-wifi-guard.sh on UniFi APs.
# Checks reachability, then over SSH ensures the guard script is present,
# up-to-date (md5), executable, persisted, cron-installed and running.
# Re-run any time — it only acts where something is missing/outdated.

set -u

# ------------------------------ CONFIG --------------------------------------
AP_LIST="${AP_LIST:-/etc/gw-guard/aps.txt}"   # one host per line (ip or user@ip), # comments ok
SSH_USER="${SSH_USER:-ubnt}"                  # default UniFi ssh user
SSH_KEY="${SSH_KEY:-}"                         # path to private key (recommended)
SSH_PASS="${SSH_PASS:-}"                       # optional: password auth via sshpass
SSH_TIMEOUT="${SSH_TIMEOUT:-8}"               # ssh connect timeout (s)
PING_TIMEOUT="${PING_TIMEOUT:-2}"             # reachability ping timeout (s)
PARALLEL="${PARALLEL:-40}"                     # concurrent APs

DOWNLOAD_URL="${DOWNLOAD_URL:-http://YOUR.SERVER/gw-wifi-guard.sh}"  # AP fetches from here
REMOTE_PATH="${REMOTE_PATH:-/etc/persistent/gw-wifi-guard.sh}"
LOCAL_SCRIPT="${LOCAL_SCRIPT:-/etc/gw-guard/gw-wifi-guard.sh}"       # master copy (for md5)
EXPECTED_MD5="${EXPECTED_MD5:-}"              # empty = derive from LOCAL_SCRIPT

LOG="${LOG:-/var/log/gw-guard-sweep.log}"
# ----------------------------------------------------------------------------

# derive expected md5 from the master copy if not given explicitly
if [ -z "$EXPECTED_MD5" ] && [ -f "$LOCAL_SCRIPT" ]; then
    EXPECTED_MD5=$(md5sum "$LOCAL_SCRIPT" | awk '{print $1}')
fi

ssh_base() {
    local host="$1"; shift
    local opts="-o BatchMode=yes -o ConnectTimeout=$SSH_TIMEOUT \
                -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                -o LogLevel=ERROR"
    [ -n "$SSH_KEY" ] && opts="$opts -i $SSH_KEY"
    if [ -n "$SSH_PASS" ]; then
        sshpass -p "$SSH_PASS" ssh $opts "$host" "$@"
    else
        ssh $opts "$host" "$@"
    fi
}

reachable() {
    ping -c1 -W "$PING_TIMEOUT" "$1" >/dev/null 2>&1
}

# ---- remote provisioning payload (POSIX sh, runs ON the AP) -----------------
# args: $1=REMOTE_PATH  $2=DOWNLOAD_URL  $3=EXPECTED_MD5
read -r -d '' REMOTE_PAYLOAD <<'REMOTE_EOF'
REMOTE="$1"; URL="$2"; WANT="$3"
fetch() { curl -fsSL -o "$1" "$2" 2>/dev/null || wget -q -O "$1" "$2"; }
md5of() { md5sum "$1" 2>/dev/null | awk '{print $1}'; }

need=0
if [ ! -f "$REMOTE" ]; then need=1
elif [ -n "$WANT" ] && [ "$(md5of "$REMOTE")" != "$WANT" ]; then need=1; fi

if [ "$need" = 1 ]; then
    fetch "$REMOTE" "$URL" || { echo "DOWNLOAD_FAIL"; exit 20; }
    chmod +x "$REMOTE"
    if [ -n "$WANT" ] && [ "$(md5of "$REMOTE")" != "$WANT" ]; then
        echo "MD5_MISMATCH"; exit 21
    fi
    cfgmtd -w -p /etc/persistent/ >/dev/null 2>&1
    ACTION="installed"
else
    ACTION="present"
fi

# ensure cron watchdog (idempotent; re-asserts after firmware wipes)
if ! grep -qF "gw-wifi-guard.sh" /etc/crontabs/root 2>/dev/null; then
    echo '* * * * * /etc/persistent/gw-wifi-guard.sh >/dev/null 2>&1 &' >> /etc/crontabs/root
    cfgmtd -w -p /etc/persistent/ >/dev/null 2>&1
    /etc/init.d/cron restart >/dev/null 2>&1
    ACTION="$ACTION+cron"
fi

# ensure it is running right now
if ! ps 2>/dev/null | grep -v grep | grep -q "gw-wifi-guard.sh"; then
    "$REMOTE" >/dev/null 2>&1 &
    ACTION="$ACTION+started"
fi

echo "OK:$ACTION"
REMOTE_EOF
# ----------------------------------------------------------------------------

provision_one() {
    local raw="$1"
    local host="$raw"
    case "$host" in *@*) : ;; *) host="$SSH_USER@$host" ;; esac
    local ip="${host#*@}"

    if ! reachable "$ip"; then
        echo "UNREACHABLE $ip"
        return 0
    fi

    local out
    out=$(ssh_base "$host" sh -s -- "$REMOTE_PATH" "$DOWNLOAD_URL" "$EXPECTED_MD5" \
            <<< "$REMOTE_PAYLOAD" 2>/dev/null)

    case "$out" in
        OK:*)          echo "OK $ip ${out#OK:}" ;;
        DOWNLOAD_FAIL) echo "DOWNLOAD_FAIL $ip" ;;
        MD5_MISMATCH)  echo "MD5_MISMATCH $ip" ;;
        *)             echo "SSH_FAIL $ip" ;;
    esac
}

# ---- dispatch: single-host worker mode (used by xargs) ---------------------
if [ "${1:-}" = "--one" ]; then
    provision_one "$2"
    exit 0
fi

# ---- main sweep ------------------------------------------------------------
[ -f "$AP_LIST" ] || { echo "AP list not found: $AP_LIST" >&2; exit 1; }
[ -z "$EXPECTED_MD5" ] && echo "WARN: no EXPECTED_MD5 (no version enforcement)" >&2

echo "=== sweep $(date '+%F %T') md5=$EXPECTED_MD5 ===" | tee -a "$LOG"

# strip comments/blank lines, run workers in parallel, collect + tally
grep -vE '^\s*(#|$)' "$AP_LIST" | awk '{print $1}' \
  | xargs -r -P "$PARALLEL" -I{} "$0" --one "{}" \
  | tee -a "$LOG" \
  | awk '{print $1}' | sort | uniq -c | sort -rn \
  | sed 's/^/  /' | tee -a "$LOG"

echo "=== done $(date '+%F %T') ===" | tee -a "$LOG"
