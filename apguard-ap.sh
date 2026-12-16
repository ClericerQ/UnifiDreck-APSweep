#!/bin/sh
VERSION=10

GW_INTERVAL=5
GW_FAIL=4
GW_OK=3
LINK_EVERY=12
LINK_WAIT=900
LINK_WAIT_MAX=14400
LOG_MAX=200
NIGHT_REBOOT_HOUR=3

DIR=/etc/persistent
LOG=$DIR/apguard.log
PID=/var/run/apguard.pid
BACKOFF=$DIR/apguard.backoff

uptime_s() { cut -d. -f1 /proc/uptime; }

plog() {
	echo "$(date +%s)|$(uptime_s)|$1|$2" >> $LOG
	logger -t apguard "$1 $2" 2>/dev/null
	[ "$(wc -l < $LOG)" -gt "$LOG_MAX" ] && tail -n $((LOG_MAX / 2)) $LOG > $LOG.tmp && mv $LOG.tmp $LOG
}

persist() {
	[ "$1" != force ] && [ -n "$last_persist" ] && [ $(($(uptime_s) - last_persist)) -lt 900 ] && return
	last_persist=$(uptime_s)
	cfgmtd -w -p /etc/ >/dev/null 2>&1
}

get_gw() { ip route | awk '/^default/ {print $3; exit}'; }

ping_gw() {
	gw=$(get_gw)
	[ -n "$gw" ] || return 1
	ping -c1 -W2 "$gw" >/dev/null 2>&1 || ping -c1 -W2 "$gw" >/dev/null 2>&1
}

wifi_ifaces() {
	if [ -f /tmp/system.cfg ]; then
		awk -F= '/^wireless\.[0-9]+\.devname=/ {split($1, k, "."); d[k[2]] = $2}
			/^wireless\.[0-9]+\.status=enabled/ {split($1, k, "."); e[k[2]] = 1}
			END {for (i in d) if (e[i]) print d[i]}' /tmp/system.cfg | while read -r i; do
			[ -d /sys/class/net/$i ] && echo "$i"
		done
	else
		ls /sys/class/net | grep -E '^(wifi[0-9]+ap[0-9]+|ra[i]?[0-9]+|ath[0-9]+)$'
	fi
}

wifi_is_up() {
	for i in $(wifi_ifaces); do
		ifconfig "$i" 2>/dev/null | grep -q UP && return 0
	done
	return 1
}

wifi_off() {
	for i in $(wifi_ifaces); do ifconfig "$i" down 2>/dev/null; done
}

wifi_on() {
	for i in $(wifi_ifaces); do ifconfig "$i" up 2>/dev/null; done
}

uplink_ports() {
	dev=$(ip route | awk '/^default/ {print $5; exit}')
	if [ -n "$dev" ] && [ -d /sys/class/net/$dev/brif ]; then
		ls /sys/class/net/$dev/brif | grep -E '^(eth|lan|port)[0-9]+$'
		return
	fi
	echo eth0
}

link_ok() {
	for p in $(uplink_ports); do
		[ "$(cat /sys/class/net/$p/carrier 2>/dev/null)" = 1 ] && return 0
	done
	return 1
}

backoff_n() {
	n=$(sed -n 1p $BACKOFF 2>/dev/null)
	echo ${n:-0}
}

link_wait() {
	w=$LINK_WAIT
	i=$(backoff_n)
	while [ "$i" -gt 0 ] && [ "$w" -lt "$LINK_WAIT_MAX" ]; do w=$((w * 2)); i=$((i - 1)); done
	[ "$w" -gt "$LINK_WAIT_MAX" ] && w=$LINK_WAIT_MAX
	echo $w
}

link_bounce() {
	for p in $(uplink_ports); do ifconfig $p down 2>/dev/null; done
	sleep 5
	for p in $(uplink_ports); do ifconfig $p up 2>/dev/null; done
}

do_reboot() {
	plog REBOOT "$1"
	persist force
	sync
	reboot
	sleep 120
}

[ -f $PID ] && kill -0 "$(cat $PID 2>/dev/null)" 2>/dev/null && exit 0
echo $$ > $PID
trap '[ "$(cat $PID 2>/dev/null)" = $$ ] && rm -f $PID' EXIT INT TERM

plog START "v$VERSION gw=$(get_gw) up=$(uptime_s)"

state=unknown
bad=0
good=0
tick=0
linkbad=0
link_since=0
outage_since=0

while :; do
	if ping_gw; then
		good=$((good + 1)); bad=0
		if [ "$good" -ge "$GW_OK" ] && [ "$state" != up ]; then
			wifi_is_up || wifi_on
			[ -f $BACKOFF ] && rm -f $BACKOFF && persist force
			state=up
			if [ "$outage_since" -gt 0 ]; then
				plog WIFI_ON "outage=$(($(uptime_s) - outage_since))s"
				outage_since=0
				persist
			else
				plog WIFI_ON "boot"
			fi
		fi
	else
		bad=$((bad + 1)); good=0
		lim=$GW_FAIL
		[ "$state" = unknown ] && lim=1
		if [ "$bad" -ge "$lim" ]; then
			if [ "$state" != down ]; then
				state=down
				outage_since=$(uptime_s)
				outage_new=1
				plog WIFI_OFF "gw=$(get_gw) link=$(link_ok && echo up || echo down)"
			fi
			wifi_is_up && wifi_off
			[ "$outage_new" = 1 ] && persist force && outage_new=0
		fi
	fi

	tick=$((tick + 1))
	if [ "$tick" -ge "$LINK_EVERY" ]; then
		tick=0
		[ "$(date +%H)" -eq "$NIGHT_REBOOT_HOUR" ] && [ "$(uptime_s)" -gt 3600 ] && do_reboot night
		if link_ok; then
			[ "$linkbad" -gt 0 ] && plog LINK_UP "after=$(($(uptime_s) - link_since))s"
			linkbad=0
		else
			if [ "$linkbad" -eq 0 ]; then
				linkbad=1
				link_since=$(uptime_s)
				plog LINK_DOWN "ports=$(uplink_ports | tr '\n' ' ')reboot_in=$(link_wait)s"
			fi
			if [ $(($(uptime_s) - link_since)) -ge "$(link_wait)" ]; then
				wait_s=$(link_wait)
				n=$(backoff_n)
				echo $((n + 1)) > $BACKOFF
				if [ "$n" -eq 0 ]; then
					do_reboot "link_down_after_${wait_s}s"
				else
					link_since=$(uptime_s)
					plog BOUNCE "after=${wait_s}s next_in=$(link_wait)s"
					persist
					link_bounce
				fi
			fi
		fi
	fi

	sleep "$GW_INTERVAL"
done
