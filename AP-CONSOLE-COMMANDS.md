# UniFi AP console command reference (dropbear + OpenWrt/BusyBox)

Commands that work on the **restricted** UniFi AP shell (U6 / U7 and newer,
OpenWrt‑derived firmware, BusyBox `sh`, dropbear SSH). This is **not** full
OpenWrt CLI — no `uci`, no `opkg`, no LuCI. The running config lives in
`/tmp/system.cfg` and the real management brain is the `mca-*` / `syswrapper.sh`
tooling, not `/etc/config/*`.

Legend:
- ✅ reliably present on the locked console
- ⚠️ present on most models but may be missing / stubbed on some firmware
- 🔒 changes state (reboots, drops WiFi, rewrites flash) — think before running

Interface naming differs by generation: older APs use `ath0/ath1/...`, newer
U6/U7 use `ra0/rai0/rax0` or `wifi0` + VAPs. Always discover names first with
`iw dev` rather than assuming.

---

## 1. Find the WLAN SSIDs / interfaces  (from your list)

```sh
iwconfig                 # legacy per-VAP view (ESSID, freq, rate, AP MAC)
iw dev                   # modern: phy + Interface list, addr, type, channel
```

Only WLAN ESSIDs, ignore physical/phy noise:

```sh
iwconfig 2>/dev/null | awk '/ESSID/{found=1} found{print; if(/^$/)found=0}'
```

Just the interface names (feed these to the loops below):

```sh
iw dev | awk '/Interface/{print $2}'
```

Just the SSID strings, deduped:

```sh
iw dev | awk -F'ssid ' '/ssid /{print $2}' | sort -u
# or from config (authoritative, includes disabled ones):
grep -o 'essid=.*' /tmp/system.cfg | sort -u
```

---

## 2. Read the current config  (from your list, extended)

```sh
cat /tmp/system.cfg              # running config (the source of truth at runtime)
cat /tmp/running.cfg             # ⚠️ some builds keep a second copy
grep essid /tmp/system.cfg       # SSIDs
grep status=disabled /tmp/system.cfg   # disabled VAPs
ip a | grep vlanid               # VLANs / current sub-interfaces
```

More config lookups worth having:

```sh
grep -n '^wireless\.' /tmp/system.cfg      # whole wireless block, line-numbered
grep hide_ssid /tmp/system.cfg             # hidden-SSID flags
grep -E 'security|wpa|psk' /tmp/system.cfg # encryption per VAP (⚠️ shows PSKs)
grep -E 'channel|txpower|ht|vht|he' /tmp/system.cfg   # radio settings
grep -E 'radio\.[0-9]' /tmp/system.cfg     # per-radio (2.4/5/6 GHz) settings
grep -E 'mgmt|inform|authkey|cfgversion' /etc/persistent/cfg/mgmt   # adoption/mgmt
```

Persistent vs. runtime config (important — `/tmp` is volatile):

```sh
ls -l /etc/persistent/                     # what actually survives reboot
cat  /etc/persistent/cfg/mgmt              # inform URL, auth key, cfg version
cat  /etc/board.info                       # board / model identity
cat  /proc/ubnthal/system.info             # model, version, serial, MACs, temp
```

---

## 3. Force / apply / persist config  (from your list, extended)

```sh
syswrapper.sh apply-config       # 🔒 full re-init from /tmp/system.cfg (reloads WiFi)
```

Related lifecycle commands:

```sh
cfgmtd -w -p /etc/persistent/    # 🔒 commit persistent partition to flash
cfgmtd -r -p /tmp/               # read stored config back into /tmp
save-config                      # ⚠️ shortcut wrapper on some builds
syswrapper.sh restore-default    # 🔒 factory reset (== set-default)
set-default                      # 🔒 factory reset alias
reboot                           # 🔒 clean reboot
poweroff                         # 🔒 halt (rarely useful on a headless AP)
```

---

## 4. Bridges, VLANs, interfaces  (from your list, extended)

```sh
brctl show                       # bridge topology (br0, radios, eth, VLANs)
brctl showmacs br0               # MAC forwarding table on the bridge
ip a | grep vlanid               # VLAN sub-interfaces
```

General network state:

```sh
ip -br addr                      # compact addr view of every iface
ip -br link                      # up/down + MACs
ip route                         # routing table (find the default gateway here)
ip neigh                         # ARP/ND neighbour cache
arp -an                          # legacy ARP view
ifconfig <iface>                 # per-iface counters/flags
netstat -tnlp                    # listening sockets (dropbear :22, etc.)
netstat -rn                      # routes, numeric
cat /proc/net/dev                # raw per-iface RX/TX counters
```

Default gateway (what the guard script pings):

```sh
ip route | awk '/^default/{print $3; exit}'
```

Ethernet / uplink link state:

```sh
ethtool eth0                     # ⚠️ speed/duplex/link (if ethtool present)
cat /sys/class/net/eth0/carrier  # 1 = link up, 0 = down  (always available)
cat /sys/class/net/eth0/speed    # link speed in Mb/s
swconfig dev switch0 show        # ⚠️ only on models with a switch chip
```

---

## 5. Wireless service dump / live status  (from your list, extended)

```sh
mca-dump | grep -A 20 vap_table      # the VAP table the controller sees
mca-dump                             # full JSON inform payload (state as reported)
mca-dump | grep -A 40 radio_table    # radio channels, txpower, utilization
```

UniFi-specific status helpers:

```sh
mca-status                           # ⚠️ short human status
info                                 # model, fw, IP, MAC, uptime, adopt status
mca-cli-op info                      # ⚠️ non-interactive info on newer fw
stainfo                              # ⚠️ associated-station summary
wstalist                             # ⚠️ connected clients as JSON (mac/rssi/rate)
```

Per-VAP client lists (pick what your model supports):

```sh
wlanconfig ath0 list                 # ⚠️ older: MAC, aid, chan, rate, rssi, idle
wlanconfig ath0 list sta             # ⚠️ verbose station list
iw dev ra0 station dump              # modern: signal, tx/rx rate, bytes, per client
iw dev ra0 station dump | grep -c Station   # client count on that VAP
```

Radio / RF diagnostics:

```sh
iw dev ra0 info                      # channel, width, txpower for that VAP
iw dev ra0 survey dump               # channel busy time (airtime/noise)
iwconfig ra0 | grep -E 'Signal|Noise'
athstats -i wifi0                    # ⚠️ Atheros PHY stats (older)
apstats                              # ⚠️ AP-wide RF stats (older)
80211stats -i ath0                   # ⚠️ 802.11 counters (older)
```

Scan for neighbouring APs (⚠️ may be blocked while VAPs are up):

```sh
iw dev ra0 scan | grep -E 'SSID|freq|signal'
iwlist ath0 scan | grep -E 'ESSID|Channel|Quality'   # legacy variant
```

---

## 6. Set / unset WiFi  (finishing your hanging section)

Two levels: **soft** (stop beacons, no config change — what the guard uses) and
**hard** (rewrite config so the controller-visible state actually changes).

### Soft: stop / start beaconing (non-destructive, survives inform cycles)

```sh
# stop beaconing on every VAP (clients drop, SSID disappears, config untouched)
for v in $(iw dev | awk '/Interface/{print $2}'); do ifconfig "$v" down; done

# bring them back with a clean wireless re-init
syswrapper.sh apply-config           # 🔒 re-reads /tmp/system.cfg, restarts hostapd

# single VAP only
ifconfig ra0 down                    # stop
ifconfig ra0 up                      # start (may need apply-config to re-beacon)
```

This is exactly the guard's approach: `ifconfig down` edits no config, so a
controller provision/inform can't quietly "fix" it back — the loop just re‑downs
it. Re‑enable only on the down→up transition via `apply-config`.

### Hard: actually disable a VAP in config (persists, controller sees it)

```sh
# flip status for a VAP block in the running config, then apply
sed -i 's/^\(wireless\.1\.status=\).*/\1disabled/' /tmp/system.cfg   # 🔒
syswrapper.sh apply-config                                          # 🔒
cfgmtd -w -p /etc/persistent/                                       # 🔒 persist
```

> ⚠️ A hard change fights the controller: on the next provision it will be
> overwritten by the controller's config. Only do this on APs you've removed
> from controller management, or you'll flap. For the guard use-case, prefer the
> soft method above.

### Radio on/off (whole band)

```sh
iw dev wifi0 set txpower fixed 0     # ⚠️ minimal power (crude "off", model-dependent)
ifconfig wifi0 down                  # 🔒 down the phy's base iface if present
```

---

## 7. Clients / association troubleshooting

```sh
iw dev ra0 station dump              # per-client signal, rates, inactivity, bytes
wlanconfig ath0 list                 # ⚠️ older per-VAP table
mca-dump | grep -A 5 sta_table       # what the controller thinks is connected
brctl showmacs br0 | grep <mac>      # which bridge port a MAC lives on
```

Kick / debug a single client:

```sh
iw dev ra0 station del <MAC>         # ⚠️ deauth one client (may be restricted)
grep -i <mac> /var/log/messages      # assoc/deauth history in syslog
```

---

## 8. Controller / adoption

```sh
info                                 # adoption state, controller IP, cfg version
set-inform http://<controller>:8080/inform     # 🔒 point AP at a controller
mca-ctrl -t connect                  # 🔒 force an inform now (re-sync)
mca-ctrl -t connect -s http://<controller>:8080/inform   # 🔒 inform to specific URL
cat /etc/persistent/cfg/mgmt         # stored inform URL + auth key + cfg version
syswrapper.sh restore-default        # 🔒 unadopt / factory reset
```

Typical manual adoption from the console:

```sh
set-inform http://10.0.0.5:8080/inform   # run once, adopt in UI, run again to confirm
```

---

## 9. System health / logs

```sh
cat /proc/ubnthal/system.info        # model, serial, MACs, board temp
cat /proc/cpuinfo                    # SoC info
cat /proc/meminfo                    # memory (or: free)
free                                 # quick RAM view
uptime                               # load + uptime
df -h                                # filesystem usage (watch /tmp, overlay)
mount                                # what's mounted where (overlay, tmpfs)
ps w                                 # processes (BusyBox: ps, not ps aux)
top -b -n1                           # one-shot top
cat /proc/loadavg                    # raw load numbers
```

Temperature / hardware:

```sh
cat /proc/ubnthal/system.info | grep -i temp     # board temp if exposed
cat /sys/class/thermal/thermal_zone0/temp        # ⚠️ millidegrees C, if present
```

---

## 10. Logs / live watching

```sh
logread                              # syslog ring buffer
logread -f                           # follow live
logread | grep gw-wifi-guard         # the guard's own messages
dmesg                                # kernel log (WiFi driver, resets, OOM)
dmesg | grep -iE 'wifi|ath|mt79|reset'   # radio/driver events
cat /var/log/messages                # ⚠️ if persisted to file on this model
logger -t test "hello"               # write a syslog line (test logging path)
```

Guard-specific (your project):

```sh
logread | grep gw-wifi-guard         # what the daemon decided
ps | grep gw-wifi-guard              # is the daemon alive
cat /etc/crontabs/root               # is the watchdog cron line present
ls -l /etc/persistent/gw-wifi-guard.sh   # is the script installed + persisted
md5sum /etc/persistent/gw-wifi-guard.sh  # compare to server master copy
```

---

## 11. Connectivity / reachability from the AP

```sh
ping -c3 -W2 $(ip route | awk '/^default/{print $3; exit}')   # ping the gateway
ping -c3 8.8.8.8                     # raw internet reachability (ICMP)
traceroute 8.8.8.8                   # ⚠️ if present
nslookup unifi 2>/dev/null           # ⚠️ DNS resolution test (BusyBox)
wget -qO- http://<server>/gw-wifi-guard.sh | head   # can the AP fetch the script?
curl -s http://<server>/ -o /dev/null -w '%{http_code}\n'   # ⚠️ if curl present
```

---

## 12. Firmware / flash  (🔒 dangerous — read twice)

```sh
cat /etc/board.info                  # current fw / board
fwupdate.real -c                     # ⚠️ check pending firmware
fwupdate.real -m /tmp/fw.bin         # 🔒 flash a local image (bricking risk)
upgrade <url>                        # 🔒 wrapper on some models
cat /proc/mtd                        # flash partition layout
fwprintenv                           # ⚠️ u-boot env (may be absent/locked)
```

> Only flash if you know the exact model image. A wrong image or an interrupted
> write bricks the AP. Prefer controller-driven upgrades.

---

## 13. Handy one-liners for the guard workflow

```sh
# All VAP names, one per line (drives the disable loop)
iw dev | awk '/Interface/{print $2}'

# Are any beacons up right now?
iw dev | awk '/Interface/{print $2}' | while read v; do
  echo "$v: $(ifconfig "$v" 2>/dev/null | grep -q UP && echo UP || echo DOWN)"
done

# Gateway reachable? (exit 0 = yes) — mirrors the daemon's check
GW=$(ip route | awk '/^default/{print $3; exit}'); ping -c3 -W2 "$GW" >/dev/null 2>&1 && echo up || echo down

# Emergency: drop all WiFi now, no config change
for v in $(iw dev | awk '/Interface/{print $2}'); do ifconfig "$v" down; done

# Bring it all back cleanly
syswrapper.sh apply-config
```

---

## Notes / gotchas

- **`/tmp` is volatile.** `/tmp/system.cfg` is regenerated on boot/provision from
  the persistent config + controller. Edit it only for transient tests; persist
  real changes with `cfgmtd -w -p /etc/persistent/`.
- **The controller wins.** Any hard config change is overwritten on the next
  provision/inform. Non-destructive `ifconfig down` (the guard's method) is the
  only reliable way to override WiFi state without fighting the controller.
- **BusyBox, not bash / not GNU.** No `ps aux`, no `grep -P`, limited `awk`/`sed`.
  Keep one-liners POSIX. (The AP-side guard script is BusyBox `sh`; the server
  sweep is bash.)
- **Command availability varies by generation.** ⚠️-marked tools (`athstats`,
  `wlanconfig`, `iwlist scan`, `ethtool`, `curl`, `fwprintenv`) exist on some
  models/firmware and not others — discover, don't assume. When in doubt use the
  ✅ primitives: `iw`, `ip`, `iwconfig`, `cat /proc/...`, `mca-dump`,
  `syswrapper.sh`, `cfgmtd`.
- **Interface names differ.** Enumerate with `iw dev` every time; don't hardcode
  `ath0` vs `ra0`.
