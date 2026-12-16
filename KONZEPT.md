# AP-Guard: Konzept

Ziel: AP sendet keine SSID, solange das Gateway nicht erreichbar ist. Bei Linkverlust Neustart (neue Autonegotiation). Server stellt Script, Cronjob und Autostart selbstheilend wieder her und sammelt die Ausfall-Logs.

## Komponenten

| Datei | Läuft auf | Sprache | Aufgabe |
|---|---|---|---|
| `apguard-ap.sh` | AP | sh (BusyBox) | Gateway-/Link-Überwachung, WLAN aus/an, Reboot, Event-Log |
| `apguard-server.sh` | Server (br10) | bash | AP-Scan, Selfheal per SSH, Log-Abholung, Report |
| `aps.txt` | Server | Text | Erkennung: MAC-Präfix/volle MAC oder Hostname-Glob |
| `apguard.conf` (optional) | Server | bash | Überschreibt `NET_IF`, `SSH_USER`, `SSH_KEY`, ... |

## AP-Logik

- Gateway = Default-Route, Ping alle 5 s (2 Versuche je Check).
- 4 Fehlchecks in Folge (~20 s) → alle aktiven VAPs `ifconfig down` (keine Beacons; VAP-Liste aus `/tmp/system.cfg`, `devname` mit `status=enabled`). Wird bei Ausfall in jedem Zyklus erzwungen.
- 3 Erfolgs-Checks in Folge → WLAN an (`ifconfig up` auf denselben VAPs; `apply-config` stellt sie nicht wieder her). Kein Flattern.
- Beim Start: erster Fehlcheck schaltet sofort ab (WLAN ist nach Boot standardmäßig an).
- Link weg: nach 15 min einmal `reboot`, danach nur noch Port-Bounce (`eth0` down/up) nach 30, 60, 120, max. 240 min, WLAN bleibt aus. Zähler `/etc/persistent/apguard.backoff`, Reset sobald Gateway erreichbar.
- Link up, Gateway weg: nur WLAN aus, kein Reboot.
- Nacht-Reboot täglich um 3 Uhr AP-Zeit (`NIGHT_REBOOT_HOUR`), nur bei Uptime > 1 h.
- Nach einem Reboot ist die SSID ca. 1–2 min sichtbar.
- Single Instance über PID-Datei.
- Event-Log `/etc/persistent/apguard.log`: `epoch|uptime|EVENT|detail`
  Events: `START`, `WIFI_OFF`, `WIFI_ON outage=Ns`, `LINK_DOWN`, `LINK_UP`, `BOUNCE`, `REBOOT reason`. Auf 200 Zeilen begrenzt, per `cfgmtd -w -p /etc/` bei WLAN-Aus, vor Reboot und nach Ausfallende in den Flash geschrieben.

## Server-Logik (`apguard-server.sh sweep`, per Cron alle 5 min, eingerichtet durch `install.sh`)

1. Nachbarn in `br10` ermitteln (arp-scan, sonst nmap-ARP-Ping + `ip neigh`).
2. Filter: MAC (Präfix) oder Reverse-DNS-Hostname gegen `aps.txt`.
3. Pro AP parallel ein SSH-Aufruf; das Script kommt über stdin:
   - md5 abweichend/fehlt → Script schreiben, alten Prozess beenden
   - Cronjob `* * * * *` fehlt → in `/tmp/system.cfg` (`cron.N.*`, übersteht Reboot) und in die laufende Crontab eintragen, `crond` sicherstellen
   - Prozess läuft nicht → starten
   - Änderungen mit `cfgmtd -w -p /etc/` persistieren
4. Im selben SSH-Aufruf wird das AP-Log geholt und neu-dedupliziert in `aplogs/<mac>.log` angehängt.
5. `report`: pro AP Starts, WLAN-Aus-Events, Ausfallsumme/-max, Link-Downs, Reboots.

## Abdeckung der bisherigen Scripte

| Anforderung | `gw-wifi-guard.sh` + `server-to-client.sh` | `UnifiAP-GwLoss` | neu |
|---|---|---|---|
| Gateway-Ping, WLAN aus/an | ja (aus nach 4×15 s) | ja (aus nach 300 s) | ja, 4×5 s, Hysterese beim Einschalten |
| Link-Überwachung + Reboot | nein | nein | ja |
| Reboot bei Gateway-Ausfall | ja (1 h) | nein | nein |
| Script per Selfheal, md5 | ja, braucht Web-Download | ja, per stdin | ja, stdin |
| Cron wiederherstellen | ja | ja | ja |
| Autostart nach Reboot | nein | nein | ja, Cron aus `system.cfg` (`rc.poststart` läuft auf der Firmware nicht) |
| AP-Erkennung per Scan (MAC) in br10 | nein, feste IP-Liste | ja, MAC-Liste | ja, MAC-Präfix + Hostname |
| Ausfall-Log + Abholung + Report | nein | nein | ja |
| Bootloop-Schutz | nein | nein | ja |

## Offene Punkte / Annahmen

- SSH-User `viconnect`, Key per `SSH_KEY`; Testlauf mit `SSH_JUMP`/`AP_HOSTS` von außen. Nach Reboot startet das Script per Cron innerhalb ~1–2 min. Eine Controller-Provisionierung entfernt den Cron-Eintrag, der nächste Sweep legt ihn neu an.
- `aps.txt`: MAC-Präfixe der Testgeräte (0c:ea:14, 90:41:b2, 74:ac:b9).
- Gateway-Check pingt die Default-Route des APs. Blockiert die Firewall ICMP zum Gateway, gilt das als Ausfall (gewünscht für den Test).
- Mögliche Erweiterung: Link-Speed prüfen (z. B. < 100 Mbit/s trotz Gigabit-Port → Reboot).
