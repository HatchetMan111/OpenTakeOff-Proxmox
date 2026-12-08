# OpenTakeoff – Proxmox VE Installer

Ein **Einzeiler** installiert [OpenTakeoff](https://github.com/Kentucky-ai/opentakeoff) als
LXC-Container auf **Proxmox VE** – im Stil der
[Proxmox VE Community Scripts](https://community-scripts.github.io/ProxmoxVE).

OpenTakeoff ist eine freie (AGPL-3.0) Desktop-Anwendung für **Takeoff, Kalkulation und Angebote**
im Bau- und Ausbaugewerbe: Pläne am kalibrierten Maßstab messen (Flächen, Längen, Stückzahlen,
Abzüge), Mengen in Kalkulationen mit Assemblies, Preislisten, Lohnsätzen und Zuschlägen
überführen, Angebote und Bid Sheets als XLSX/PDF ausgeben. Alles bleibt lokal.

Der Installer packt die Web-Variante davon in einen Container:
**React-19/Vite-Frontend + FastAPI-Backend (Python 3.12)**, erreichbar unter
`http://<CT-IP>:8080` – geschützt mit HTTP Basic Auth.

---

## Installation (Einzeiler)

Auf dem **Proxmox-Host als root**:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)"
```

Das Skript

1. wählt die **nächste freie Container-ID** und einen **Storage automatisch** (Thin-Pool wie
   `local-lvm` zuerst, nie die Host-Root-Platte),
2. legt einen **unprivilegierten Debian-13-LXC** an (`opentakeoff`, 4 vCPU, 4 GB RAM, 16 GB Disk,
   `onboot=1`, `nesting=1`),
3. installiert im Container Python 3.12 (via `uv`, weil Debian 13 nur 3.13 hat), Node 22,
   nginx, baut das React-Frontend und richtet den Dienst ein,
4. verifiziert Dienst + HTTP und gibt **URL, Benutzer und Passwort** aus.

Dauer: etwa 10–20 Minuten (der Frontend-Build und `pip install` dominieren).

### Optionen

```bash
# eigene CT-ID, mehr RAM
bash -c "$(wget -qLO - …/install/opentakeoff.sh)" --id 214 --memory 8192

# neueste Upstream-Version statt des gepinnten Releases
bash -c "$(wget -qLO - …/install/opentakeoff.sh)" --update --app-version latest
```

| Option | Bedeutung | Standard |
| --- | --- | --- |
| `--id <CTID>` | Container-ID | nächste freie |
| `--hostname <NAME>` | Container-Name | `opentakeoff` |
| `--cores <N>` | vCPU | 4 |
| `--memory <MB>` | RAM in MB | 4096 |
| `--disk <GB>` | Disk in GB | 16 |
| `--storage <NAME>` | Storage für rootfs | automatisch (Thin-Pool zuerst) |
| `--bridge <NAME>` | Netzwerk-Bridge | erste `vmbrX` |
| `--ip <CIDR>` / `--gateway <IP>` | statische IP statt DHCP | DHCP |
| `--web-port <PORT>` | Port der Web-UI | 8080 |
| `--app-version <REF>` | Tag/Branch/Commit oder `latest` | `v1.0.43` |
| `--webui-user <NAME>` | Basic-Auth-Benutzer | `admin` |
| `--force` | vorhandenen Container ersetzen (**löscht alle Daten**) | – |
| `--yes` | Rückfragen bejahen | – |
| `--update` | Installation aktualisieren | – |
| `--uninstall` | Container löschen | – |
| `--status` | Status, URL, Version, Zugangsdaten | – |
| `--logs [N]` | letzte N Dienst-Log-Zeilen | 80 |
| `--help` | Hilfe | – |

Wichtig bei `bash -c "$(…)"`: Optionen funktionieren auch ohne `--`-Trenner
(`… )" --update` wird ebenfalls verstanden).

---

## Nach der Installation

| Was | Wo |
| --- | --- |
| Web-UI | `http://<CT-IP>:8080` (Benutzer/Passwort stehen in der Summary) |
| Health (ohne Login) | `http://<CT-IP>:8080/api/health` |
| Zugangsdaten im Container | `/root/opentakeoff-zugang.txt` |
| Projektdaten | `/var/lib/opentakeoff/workspace/projects` |
| Dienst-Konfiguration | `/etc/opentakeoff/opentakeoff.env` |
| Dienst-Log | `journalctl -u opentakeoff` |

Der Container startet beim Boot automatisch (`onboot=1`), `opentakeoff.service` und `nginx`
sind `enabled`, der Dienst hat `Restart=always`.

### Update

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)" --update
```

Das lädt den Installer-Stand neu, tauscht den Quellbaum gegen den gepinnten Commit, baut das
Frontend nur bei geändertem Commit neu und startet die Dienste. **Secrets und Passwörter bleiben
erhalten** – angemeldete Browser und Projekt-Links funktionieren weiter.

### Neueste Upstream-Version statt Pin

```bash
bash -c "$(wget -qLO - …/install/opentakeoff.sh)" --update --app-version latest
```

### Deinstallation

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)" --uninstall
```

Löscht den Container samt Daten (fragt nach; mit `--yes` ohne Rückfrage).

---

## Architektur

```
LAN ──> nginx :8080 ──> 127.0.0.1:8765  (backend/local_server.py, OTP_LOCAL=1)
          │  Basic Auth          │  Single-User-Mode, bindet nur Loopback
          │  X-OTP-Local-Token   │  SPA aus backend/static + JSON-API
          └─ statische Assets    └─ Projekte als JSON in /var/lib/opentakeoff/workspace
```

**Warum nginx davor?** Der Upstream-Local-Mode ist absichtlich auf Loopback beschränkt
(DNS-Rebinding-Schutz). nginx ist die LAN-Frontdoor: es setzt den Local-Token-Header, reicht
Host/Origin durch (damit im UI erzeugte Links auf die echte LAN-Adresse zeigen; die Allowlist
des Dienstes wird bei jedem Start aus den Container-IPs gebildet) und verlangt Basic Auth.

**Warum Python 3.12 per `uv`?** Der Upstream verlangt zwingend 3.12
(`rapidocr-onnxruntime 1.4.4` hat keinen 3.13-Build, `requirements.txt` bricht auf 3.13+
absichtlich ab). Debian 13 liefert nur 3.13 – `uv` holt CPython 3.12 ohne Fremd-Repository,
geprüft per SHA256.

**Warum Node 22?** Das Frontend baut mit Vite 8 (Debian-13-Node 20.19 reicht dafür), aber der
Upstream startet seine Geometry-Engine mit `--experimental-strip-types` – das kann Node 20 nicht.
Node 22.23.5 wird aus dem offiziellen Release geholt (SHA256-geprüft).

---

## Dateien in diesem Repo

| Datei | Zweck |
| --- | --- |
| `install/opentakeoff.sh` | Host-Installer (LXC anlegen, Modi `--update/--uninstall/--status/--logs`) |
| `deploy/inner.sh` | In-Container-Setup (apt, uv/Python 3.12, Node 22, Build, nginx, Dienst, Verifikation) |
| `deploy/nginx-opentakeoff.conf` | nginx-Frontdoor (Basic Auth, Token-Header, Proxy) |
| `deploy/opentakeoff.service` | systemd-Unit (`Restart=always`, `After=network-online.target`) |
| `deploy/start-opentakeoff.sh` | Start-Wrapper (ermittelt die LAN-IP für die Host-Allowlist) |
| `tools/local-e2e.sh` | End-to-End-Test ohne Proxmox (echte Builds, echter Server, echtes nginx) |
| `test/run-harness.sh` | Installer-Logik-Tests mit gemocktem `pct`/`pveam`/`pvesm` |

---

## Selbst testen

```bash
# kompletter E2E-Lauf ohne Proxmox (Sandbox in /tmp, echte Builds; ~15 min)
bash tools/local-e2e.sh

# Installer-Logik ohne Proxmox-Host (schnell, gemocktes PVE)
bash test/run-harness.sh
```

---

## Fehlersuche

Bei einem Fehler gibt der Installer **die komplette Kette** aus: Exit-Code, Zeile, Befehl,
Aufrufer-Stack, Setup-Log, `journalctl`-Auszug, apt/pip/npm/build-Logs.

Volles Trace (jeder Befehl):

```bash
OPENTAKEOFF_TRACE=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)"
# Host:      /tmp/opentakeoff-install.log
# Container: /root/opentakeoff-trace.log
```

Häufige Ursachen:

| Symptom | Ursache / Lösung |
| --- | --- |
| `pct create` scheitert mit „unable to parse … volume" | Template-Name falsch aufgelöst – `pveam list <storage>` prüfen (Installer nutzt `grep -oE`, nicht `$NF`). |
| Web-UI gibt **500 Internal Server Error**, `/api/health` aber 200 | Die Basic-Auth-Datei lag im 0700-Konfigverzeichnis; nginx (`www-data`) bekam „Permission denied". Behoben in v1.0.5: die Datei liegt unter `/etc/nginx/opentakeoff.htpasswd` (0640 root:www-data), und die Verifikation behandelt einen Login-Fehler als harten Abbruch. Sofort-Fix im laufenden CT: `chmod 0755 /etc/opentakeoff && chmod 0644 /etc/opentakeoff/htpasswd && systemctl reload nginx`. |
| `--force --id <ID>` will einen fremden Container löschen | Seit v1.0.4 prüft der Installer vor **jeder** Löschung (`--force`, `--uninstall`, `--update`, Aufräumen nach Fehler) den Hostnamen in der CT-Config. Gehört der Container nicht zu OpenTakeoff, bricht er ab und nennt den gefundenen Namen. |
| `pct create`: „CT <ID> already exists" | Die ID war belegt (auch von einem anderen Node oder gestoppt). Behoben in v1.0.3: `find_free_id` liest zusätzlich `/etc/pve/lxc` und `/etc/pve/qemu-server`, und vor `pct create` prüft der Installer die ID erneut. |
| `pct create`: „lvm name 'vztmpl/…' contains illegal characters" | Der Template-Storage war der rootfs-Storage. LVM-Thin/Dir-Rootfs können keine Templates halten – sie liegen auf einem Storage mit Content `vztmpl` (meist `local`). Behoben in v1.0.1: der Installer ermittelt beide Storages getrennt (`pvesm status --content vztmpl`). |
| Storage wird mit „0.0 GB frei" gemeldet | PVE 9 schreibt `145.00 GiB  7.64%` (Prozent klebt am Wert). Behoben in v1.0.3: der Parser erkennt alle drei `pvesm status`-Formate (PVE 9 mit `%`, PVE 8 ohne, reine Bytes) und rechnet mit `LC_ALL=C`. |
| Container startet nicht, Status `stopped` | Template-Architektur passt nicht zum Host (arm64 vs. amd64). Der Installer filtert nach Host-Arch; `uname -m` prüfen. |
| `apt-get update` scheitert an DNS | Der Installer setzt Fallback-Nameserver und prüft 3× in Folge. Host-DNS/Bridge prüfen. |
| Nach `--update` HTTP 401 im Browser | Der Local-Token wurde neu erzeugt – Passwort erneut aus der Summary übernehmen bzw. `/root/opentakeoff-zugang.txt` im CT lesen. |
| UI lädt, API antwortet 403 | nginx erreicht den Server nicht auf `127.0.0.1:8765` – `journalctl -u opentakeoff` prüfen. |

---

## Lizenz / Herkunft

- **OpenTakeoff** – [Kentucky-ai/opentakeoff](https://github.com/Kentucky-ai/opentakeoff), **AGPL-3.0**.
  Dieses Repo installiert den unveränderten Upstream-Code; die Lizenz des Upstreams gilt für die App.
- **Dieser Installer** – frei verwendbar. Kein offizielles Projekt von Kentucky AI; bitte dort
  keine Support-Anfragen zu diesem Installer stellen.
- KI-Funktionen (Plan-Indexer, Vision-Modelle) sind optional und laufen über ein
  Kentucky-AI-Konto. Takeoff, Kalkulation, Angebote und Exporte funktionieren ohne Konto vollständig lokal.
