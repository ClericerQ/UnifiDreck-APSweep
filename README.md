# WiFi Gateway Guard for UniFi APs

A two‑part watchdog that stops UniFi access points from broadcasting SSIDs when
they have no upstream connectivity, and keeps the whole fleet self‑healing.

- **AP side** — `gw-wifi-guard.sh` runs *on each AP*. It pings the gateway; if
  the gateway is unreachable it disables WiFi (stops beaconing), re‑enables it
  when connectivity returns, and reboots the AP after a long outage.
- **Server side** — `server-to-client.sh` runs *on a central server*. It sweeps
  the AP list over SSH and makes sure the guard script is installed, current,
  persisted, cron‑scheduled and running — repairing anything that's missing
  (e.g. after a firmware update wiped it).

Target hardware: UniFi U6 / U7 and newer (OpenWrt‑derived firmware, BusyBox
`sh` — **not** bash).

---

## Why this exists

A UniFi AP with a dead uplink (bad coax modem, flaky backhaul, etc.) still
broadcasts its SSID. Clients associate to it and then have no internet. This
project makes the SSID disappear while the uplink is down, so clients roam to a
working AP instead.

---

## How it works

```
                 server-to-client.sh (cron, every 15 min)
                 ─ pings each AP, skips unreachable ones
                 ─ SSH in: is gw-wifi-guard.sh present + correct md5?
                 ─ if not: curl it down, chmod +x, persist, install cron, start
                        │
                        ▼  (installs / repairs)
   ┌─────────────────── AP ───────────────────┐
   │  gw-wifi-guard.sh (daemon loop, cron-kept)│
   │  ─ ping gateway every CHECK_INTERVAL      │
   │  ─ N fails      -> disable WiFi (ifdown)  │
   │  ─ gateway back -> re-enable (apply-config)│
   │  ─ 1h no uplink -> reboot                 │
   └───────────────────────────────────────────┘
```

**Source of truth is the server.** The AP‑side cron keeps the daemon alive
between sweeps; the server sweep re‑installs everything if a firmware update or
reboot wipes it. Update the master copy on the server → next sweep rolls it out
to the whole fleet automatically (md5 change triggers re‑download).

---

## Files

| File                    | Runs on | Purpose |
|-------------------------|---------|---------|
| `gw-wifi-guard.sh`      | AP      | The watchdog daemon (ping → disable/enable WiFi → reboot). |
| `server-to-client.sh`   | Server  | Fleet provisioner / repair sweep over SSH. |
| `aps.txt`               | Server  | AP list, one host per line (`ip` or `user@ip`, `#` comments ok). |

---

## AP side — `gw-wifi-guard.sh`

### Config (top of the script)

| Var                | Default | Meaning |
|--------------------|---------|---------|
| `GATEWAY`          | `""`    | Host to ping. Empty = auto‑detect default route. |
| `PING_COUNT`       | `3`     | Pings per check. |
| `PING_TIMEOUT`     | `2`     | Per‑check deadline (seconds). |
| `CHECK_INTERVAL`   | `15`    | Seconds between checks (loop cadence). |
| `FAIL_THRESHOLD`   | `4`     | Consecutive failed checks before WiFi is disabled. |
| `REBOOT_AFTER_SEC` | `3600`  | Total unreachable time before self‑reboot (reboot count = this ÷ `CHECK_INTERVAL`). |

With the defaults: WiFi drops ~1 min after the gateway dies, recovers within one
interval after it returns, and the AP reboots after 1 h of continuous outage.

### What it does under the hood

- **Enumerate WLAN interfaces:** `iw dev` → `Interface` lines only (physical phy
  ignored).
- **Disable WiFi:** `ifconfig <vap> down` on every VAP — stops beacons, edits no
  config, nothing the controller can clobber. Re‑applied every loop, so a
  managed daemon can't quietly bring it back up during an outage.
- **Re‑enable WiFi:** `syswrapper.sh apply-config` — full wireless re‑init so
  hostapd/beaconing returns exactly as configured. Only called on the
  down→up transition.
- **Healthy AP does nothing** but ping (enable/disable early‑return when already
  in the wanted state).
- Single‑instance lock via atomic `mkdir`, so the cron watchdog can safely try
  to (re)start it.

### Manual install on one AP (for testing)

```sh
vi /etc/persistent/gw-wifi-guard.sh     # paste + adjust vars
chmod +x /etc/persistent/gw-wifi-guard.sh
cfgmtd -w -p /etc/persistent/           # commit persistent partition to flash
/etc/persistent/gw-wifi-guard.sh &      # start now
```

In normal operation you do **not** do this by hand — the server sweep does it.

---

## Server side — `server-to-client.sh`

### Config (env vars or edit the top of the script)

| Var             | Default                                  | Meaning |
|-----------------|------------------------------------------|---------|
| `AP_LIST`       | `/etc/gw-guard/aps.txt`                  | AP list file. |
| `SSH_USER`      | `ubnt`                                   | Default SSH user (used when a line has no `user@`). |
| `SSH_KEY`       | `""`                                     | Private key path (**recommended**). |
| `SSH_PASS`      | `""`                                     | Password auth via `sshpass` (fallback). |
| `SSH_TIMEOUT`   | `8`                                      | SSH connect timeout (s). |
| `PING_TIMEOUT`  | `2`                                      | Reachability ping timeout (s). |
| `PARALLEL`      | `40`                                     | Concurrent APs (raise for large fleets). |
| `DOWNLOAD_URL`  | `http://YOUR.SERVER/gw-wifi-guard.sh`    | Where the AP curls the script from (must be reachable **by the APs**). |
| `REMOTE_PATH`   | `/etc/persistent/gw-wifi-guard.sh`       | Where it lives on the AP. |
| `LOCAL_SCRIPT`  | `/etc/gw-guard/gw-wifi-guard.sh`         | Master copy on the server (md5 source). |
| `EXPECTED_MD5`  | `""`                                     | Version to enforce. Empty = derived from `LOCAL_SCRIPT`. |
| `LOG`           | `/var/log/gw-guard-sweep.log`            | Sweep log. |

### First‑time setup

```sh
mkdir -p /etc/gw-guard
cp gw-wifi-guard.sh /etc/gw-guard/          # master copy (drives md5 / versioning)
cp server-to-client.sh /etc/gw-guard/
chmod +x /etc/gw-guard/server-to-client.sh

# AP list (one host per line; user@ optional; # for comments)
printf '%s\n' 10.0.0.11 10.0.0.12 ubnt@10.0.0.13 > /etc/gw-guard/aps.txt

# publish the script so APs can fetch it (any static web root)
cp gw-wifi-guard.sh /var/www/html/gw-wifi-guard.sh
#   -> http://YOUR.SERVER/gw-wifi-guard.sh   (set DOWNLOAD_URL to match)

# SSH auth: prefer keys (push your pubkey to the APs), else use SSH_PASS
```

### Run a sweep

```sh
DOWNLOAD_URL="http://YOUR.SERVER/gw-wifi-guard.sh" \
  /etc/gw-guard/server-to-client.sh
```

Output is tallied per status: `OK`, `UNREACHABLE`, `SSH_FAIL`, `DOWNLOAD_FAIL`,
`MD5_MISMATCH`. Full detail also goes to `$LOG`.

### Schedule it (recommended — this is what makes the fleet self‑healing)

```
# server crontab — sweep every 15 min
*/15 * * * * DOWNLOAD_URL="http://YOUR.SERVER/gw-wifi-guard.sh" /etc/gw-guard/server-to-client.sh
```

### Idempotency / what each sweep guarantees per AP

1. Reachable? (ping) — if not, skip, no SSH attempted.
2. File present **and** md5 matches master? — if not, `curl`→`chmod +x`→verify→
   `cfgmtd -w -p`.
3. Cron watchdog line present? — if not, install + persist + `cron restart`.
4. Daemon running now? — if not, start it.
5. Prints `OK:<action>`.

---

## Updating the guard script across the fleet

1. Edit `/etc/gw-guard/gw-wifi-guard.sh` (the master copy).
2. Copy it to the web root: `cp /etc/gw-guard/gw-wifi-guard.sh /var/www/html/gw-wifi-guard.sh`
3. Do nothing else. The next sweep sees the new md5, every AP re‑downloads,
   commits, and restarts the daemon. APs already current are untouched.

> Keep the master copy and the published copy in sync — the md5 is taken from
> `LOCAL_SCRIPT`, the AP downloads from `DOWNLOAD_URL`. If they differ you'll get
> `MD5_MISMATCH`.

---

## Troubleshooting

| Symptom | Check |
|---------|-------|
| `UNREACHABLE` | AP offline or ICMP blocked. Expected for dead uplinks. |
| `SSH_FAIL` | Auth (key/password), SSH user, dropbear reachable on :22. |
| `DOWNLOAD_FAIL` | `DOWNLOAD_URL` reachable **from the AP**? curl/wget present? |
| `MD5_MISMATCH` | Published file ≠ master copy. Re‑copy to the web root. |
| WiFi not dropping on outage | Lower `FAIL_THRESHOLD`; confirm `iw dev` lists the VAPs; watch `logger -t gw-wifi-guard`. |
| WiFi not coming back | Confirm `syswrapper.sh apply-config` works on that model. |
| Daemon not running on AP | `ps | grep gw-wifi-guard`; check `/etc/crontabs/root` has the line. |
| Guard gone after firmware update | Expected — the next server sweep re‑installs it. |

Logs:
- AP: `logger -t gw-wifi-guard` (syslog) + stdout when run manually.
- Server: `$LOG` (default `/var/log/gw-guard-sweep.log`).

---

## Notes / decisions worth remembering

- **BusyBox `sh` only** on the AP — no bashisms. The server script is bash.
- **Persistence caveat:** `/etc/persistent/` survives reboots after
  `cfgmtd -w -p`, but the **crontab** (`/etc/crontabs/root`) can be regenerated
  by firmware updates on some models. That's *by design* handled by the server
  sweep, which re‑asserts it. The server is the source of truth — keep the sweep
  scheduled.
- **Host keys:** the server uses `StrictHostKeyChecking=no` +
  `UserKnownHostsFile=/dev/null` on purpose — AP host keys change on firmware
  updates across a fleet and would otherwise wedge the sweep.
- **SSH auth at scale:** use key auth (`SSH_KEY`). `SSH_PASS`/`sshpass` works for
  the default UniFi password but is slower and less safe.
- **Disable method is non‑destructive** (`ifconfig down`, no config edits), so it
  survives controller inform/provision cycles without fighting them.

---

## Future‑self quick reference

```
# Add / remove APs
edit /etc/gw-guard/aps.txt

# Push a new guard version to everyone
edit /etc/gw-guard/gw-wifi-guard.sh
cp   /etc/gw-guard/gw-wifi-guard.sh /var/www/html/gw-wifi-guard.sh
# (wait for the next 15-min sweep, or run it now:)
/etc/gw-guard/server-to-client.sh

# Force-check one AP by hand
/etc/gw-guard/server-to-client.sh --one 10.0.0.11

# Watch results
tail -f /var/log/gw-guard-sweep.log

# On an AP: see what the guard is doing
logread | grep gw-wifi-guard
ps | grep gw-wifi-guard
```
