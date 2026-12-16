#!/bin/bash

DIR=$(cd "$(dirname "$0")" && pwd)
CONF=${CONF:-$DIR/apguard.conf}
[ -f "$CONF" ] && . "$CONF"

NET_IF=${NET_IF:-br10}
SSH_USER=${SSH_USER:-viconnect}
SSH_KEY=${SSH_KEY:-/root/.ssh/id_rsa}
MATCH_FILE=${MATCH_FILE:-$DIR/aps.txt}
AP_SCRIPT=${AP_SCRIPT:-$DIR/apguard-ap.sh}
LOGDIR=${LOGDIR:-$DIR/aplogs}
STATE_LOG=${STATE_LOG:-$DIR/sweep.log}
REMOTE_DIR=/etc/persistent
REMOTE_SCRIPT=$REMOTE_DIR/apguard.sh

mkdir -p "$LOGDIR"

SSH_JUMP=${SSH_JUMP:-}
AP_HOSTS=${AP_HOSTS:-}

SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=no
	-o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
	-o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa)

SUM=$(md5sum < "$AP_SCRIPT" | cut -d' ' -f1)

REMOTE='
F='$REMOTE_SCRIPT'
C=/etc/crontabs/$(id -un)
S=/tmp/system.cfg
s=ok
chg=0
if [ "$(md5sum < $F 2>/dev/null | cut -d" " -f1)" != "'$SUM'" ]; then
	cat > $F.tmp && mv $F.tmp $F && chmod 755 $F || { echo FAIL write; exit 1; }
	for p in $(ps | awk "/sh \/etc\/persistent\/apguard.sh\$/ {print \$1}"); do kill -9 $p; done
	rm -f /var/run/apguard.pid
	s=script; chg=1
else
	cat > /dev/null
fi
mkdir -p /etc/crontabs
if ! grep -qF $F $C 2>/dev/null; then
	echo "* * * * * $F >/dev/null 2>&1" >> $C
	echo $(id -un) >> /etc/crontabs/cron.update
	s=$s+cron
fi
if [ -f $S ] && ! grep -q "^cron\..*\.cmd=$F\$" $S; then
	n=$(awk -F. "/^cron\.[0-9]+\./ {if (\$2 > m) m = \$2} END {print m + 1}" $S)
	grep -q "^cron\.status=" $S || echo cron.status=enabled >> $S
	sed -i "s/^cron\.status=.*/cron.status=enabled/" $S
	printf "cron.$n.status=enabled\ncron.$n.user=$(id -un)\ncron.$n.job.1.status=enabled\ncron.$n.job.1.schedule=* * * * *\ncron.$n.job.1.cmd=$F\n" >> $S
	s=$s+boot; chg=1
fi
pidof crond >/dev/null 2>&1 || { crond -c /etc/crontabs 2>/dev/null || /etc/init.d/cron restart >/dev/null 2>&1; s=$s+crond; }
[ $chg = 1 ] && cfgmtd -w -p /etc/ >/dev/null 2>&1
if ! { [ -f /var/run/apguard.pid ] && kill -0 "$(cat /var/run/apguard.pid)" 2>/dev/null; }; then
	$F >/dev/null 2>&1 &
	s=$s+started
fi
echo "STATUS $(cat /sys/class/net/br0/address 2>/dev/null) $(cat /proc/sys/kernel/hostname) $s"
echo "---LOG---"
cat '$REMOTE_DIR'/apguard.log 2>/dev/null; true
'

ts() { date '+%F %T'; }

ssh_ap() { local h=$1; shift; ssh "${SSH_OPTS[@]}" ${SSH_JUMP:+-J "$SSH_JUMP"} "$SSH_USER@$h" "$@"; }

neighbours() {
	local cidr
	cidr=$(ip -4 -o addr show "$NET_IF" | awk '{print $4; exit}')
	[ -n "$cidr" ] || { echo "kein IPv4 auf $NET_IF" >&2; return 1; }
	if command -v arp-scan >/dev/null; then
		arp-scan -q -x -I "$NET_IF" -l 2>/dev/null
	else
		nmap -sn -n -PR "$cidr" >/dev/null 2>&1
		ip -4 neigh show dev "$NET_IF" | awk '{for (i = 1; i < NF; i++) if ($i == "lladdr") print $1, $(i + 1)}'
	fi | awk '{print tolower($2), $1}' | sort -u
}

matches() {
	local mac=$1 ip=$2 name pat
	name=$(getent hosts "$ip" | awk '{print $2; exit}')
	while read -r pat _; do
		[[ $pat =~ ^# || -z $pat ]] && continue
		pat=${pat,,}
		case $pat in
		*:*) [[ $mac == $pat* ]] && return 0 ;;
		*) [[ -n $name && ${name,,} == $pat ]] && return 0 ;;
		esac
	done < "$MATCH_FILE"
	return 1
}

merge_log() {
	local f=$LOGDIR/$1.log
	touch "$f"
	grep -vxFf "$f" <(cat) >> "$f"
}

deploy() {
	local ip=$1 mac=$2 out status
	out=$(ssh_ap "$ip" "$REMOTE" < "$AP_SCRIPT" 2>&1) || { echo "$(ts) $mac $ip FEHLER $(tail -n1 <<< "$out")"; return; }
	status=$(grep -m1 '^STATUS' <<< "$out")
	local lg n
	lg=$(sed '1,/^---LOG---$/d' <<< "$out")
	n=$(grep -c . <<< "$lg")
	if [ "$n" -gt 0 ]; then
		merge_log "${mac//:/}" <<< "$lg"
		ssh_ap "$ip" "sed -i '1,${n}d' $REMOTE_DIR/apguard.log" >/dev/null 2>&1
	fi
	date +%s > "$LOGDIR/${mac//:/}.seen"
	echo "$(ts) $mac $ip ${status#STATUS }"
}

sweep() {
	local nb mac ip n=0
	if [ -n "$AP_HOSTS" ]; then nb=$(tr ' ' '\n' <<< "$AP_HOSTS" | awk -F= '{print $2, $1}'); else nb=$(neighbours) || return 1; fi
	while read -r mac ip; do
		[ -n "$mac" ] || continue
		[ -n "$AP_HOSTS" ] || matches "$mac" "$ip" || continue
		n=$((n + 1))
		deploy "$ip" "$mac" &
	done <<< "$nb"
	wait
	local f m
	for f in "$LOGDIR"/*.seen; do
		[ -e "$f" ] || continue
		m=$(basename "$f" .seen)
		grep -qi "^${m:0:2}:${m:2:2}:${m:4:2}:${m:6:2}:${m:8:2}:${m:10:2} " <<< "$nb" && continue
		echo "$(cat "$f")|0|SERVER_OFFLINE|nicht mehr erreichbar" | merge_log "$m"
		echo "$(ts) ${m} OFFLINE seit $(date -d @"$(cat "$f")" '+%F %T')"
	done
	echo "$(ts) sweep fertig, $n AP(s) gefunden"
}

report() {
	local f mac
	for f in "$LOGDIR"/*.log; do
		[ -s "$f" ] || continue
		mac=$(basename "$f" .log)
		awk -F'|' -v mac="$mac" '
			$3 == "START" { st++ }
			$3 == "WIFI_OFF" { off++ }
			$3 == "WIFI_ON" && $4 ~ /outage=/ { split($4, a, "="); sub("s", "", a[2]); tot += a[2]; if (a[2] > max) max = a[2] }
			$3 == "LINK_DOWN" { ld++ }
			$3 == "BOUNCE" { bo++ }
			$3 == "REBOOT" { rb++; last = $1 " " $4 }
			END { printf "%s starts=%d wifi_off=%d outage_sum=%ds outage_max=%ds link_down=%d bounces=%d reboots=%d last_reboot=%s\n", mac, st, off, tot, max, ld, bo, rb, last }
		' "$f"
	done
}

case ${1:-sweep} in
sweep) exec 9>"$DIR/.sweep.lock"; flock -n 9 || exit 0; sweep | tee >(grep -vE " ok$| OFFLINE seit " >> "$STATE_LOG"); [ "$(wc -l < "$STATE_LOG" 2>/dev/null || echo 0)" -gt 5000 ] && tail -n 2500 "$STATE_LOG" > "$STATE_LOG.tmp" && mv "$STATE_LOG.tmp" "$STATE_LOG"; true ;;
report) report ;;
log) shift; cat "$LOGDIR"/${1//:/}.log ;;
*) echo "usage: $0 [sweep|report|log <mac>]"; exit 1 ;;
esac
