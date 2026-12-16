#!/bin/bash
set -e

DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/apguard.conf"
CRON=/etc/cron.d/apguard

pkgs=()
command -v nmap >/dev/null || command -v arp-scan >/dev/null || pkgs+=(nmap)
command -v ssh >/dev/null || pkgs+=(openssh-client)
command -v crontab >/dev/null || pkgs+=(cron)
[ ${#pkgs[@]} -eq 0 ] || { apt-get update && apt-get install -y "${pkgs[@]}"; }

ip -4 -o addr show "$NET_IF" | grep -q inet || { echo "NET_IF=$NET_IF hat kein IPv4, apguard.conf anpassen" >&2; exit 1; }

if [ ! -f "$SSH_KEY" ]; then
	mkdir -p "$(dirname "$SSH_KEY")"
	ssh-keygen -q -t ed25519 -N '' -C "apguard@$(hostname)" -f "$SSH_KEY"
fi

mkdir -p "$DIR/aplogs"

printf '%s\n' 'PATH=/usr/sbin:/usr/bin:/sbin:/bin' \
	"*/5 * * * * root /bin/bash \"$DIR/apguard-server.sh\" sweep >/dev/null 2>&1" > "$CRON"
chmod 644 "$CRON"
systemctl enable --now cron

echo "SSH-Key (UniFi: Device SSH Authentication):"
ssh-keygen -y -f "$SSH_KEY"
echo
/bin/bash "$DIR/apguard-server.sh" sweep
