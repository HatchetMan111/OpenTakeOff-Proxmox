#!/bin/bash
# =============================================================================
#  OpenTakeoff – Proxmox-Installer (Community-Scripts-Stil)
#
#  Erstellt einen unprivilegierten LXC (Debian 13) mit dem echten OpenTakeoff
#  (github.com/Kentucky-ai/opentakeoff, AGPL-3.0): Takeoff, Kalkulation und
#  Angebote fuer Bau-/Ausbau-Unternehmen. Plaene werden lokal gemessen
#  (Flaechen, Laengen, Stueckzahlen, Abzuege), Mengen fliessen in
#  Kalkulationen und Angebote, Export nach XLSX/PDF. Alles laeuft lokal.
#    Frontend: React 19 + Vite (SPA, im Container gebaut)
#    Backend:  Python 3.12 + FastAPI (Single-User-Local-Mode, Loopback)
#    Web-UI:   http://<CT-IP>:8080  (nginx: Basic Auth + Reverse-Proxy)
#
#  Einzeiler (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)"
#
#  Optionen:
#    --id <CTID>          Container-ID (Standard: naechste freie ID)
#    --hostname <NAME>    Container-Hostname (Standard: opentakeoff)
#    --cores <N>          vCPU-Kerne (Standard: 4; Frontend-Build braucht CPU)
#    --memory <MB>        RAM in MB (Standard: 4096; Build-Peak ~1.3 GB)
#    --disk <GB>          Disk in GB (Standard: 16)
#    --storage <NAME>     Storage fuer rootfs (Standard: automatisch, Thin-Pool zuerst)
#    --bridge <NAME>      Netzwerk-Bridge (Standard: erste vmbrX)
#    --ip <CIDR>          statische IP statt DHCP, z. B. 192.168.178.50/24
#    --gateway <IP>       Gateway zur statischen IP (Standard: x.x.x.1)
#    --web-port <PORT>    Port der Web-UI im Container (Standard: 8080)
#    --app-version <REF>  OpenTakeoff-Version: Tag, Branch, Commit oder "latest"
#                         (Standard: v1.0.43)
#    --webui-user <NAME>  Basic-Auth-Benutzer der Web-UI (Standard: admin)
#    --force              vorhandenen OpenTakeoff-Container ersetzen (loescht alle Daten)
#    --yes                Rueckfragen bejahen
#    --update             Bestehende Installation aktualisieren (Code + Abhaengigkeiten)
#    --uninstall          Container loeschen (fragt nach, es sei denn --yes)
#    --status             Status, URL, Version, Zugangsdaten anzeigen
#    --logs [N]           letzte N Log-Zeilen des Dienstes (Standard: 80)
#    --help               Hilfe anzeigen
#
#  Volles Trace (jeder Befehl) bei Installationsproblemen:
#    OPENTAKEOFF_TRACE=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)"
#    -> Trace: /tmp/opentakeoff-trace.log (Host) und /root/opentakeoff-trace.log (Container)
# =============================================================================

set -Eeuo pipefail

# ----------------------------------------------------------------- Variablen
APP_ID="opentakeoff"                # Dienstname, Systemuser, Installer-Dateiname
APP_TITLE="OpenTakeoff"
APP_VERSION_INSTALLER="1.0.4"       # Version dieses Installers
CT_HOSTNAME="opentakeoff"           # Name des Containers
SERVICE_NAME="opentakeoff"

# Dieses Repo (Installer + Deploy-Dateien)
REPO_SLUG="HatchetMan111/OpenTakeOff-Proxmox"
REPO_RAW="https://raw.githubusercontent.com/${REPO_SLUG}"
REPO_URL="https://github.com/${REPO_SLUG}"
BRANCH="main"
# Einziger Ort, an dem der Einzeiler steht (single-quoted, damit er 1:1 gedruckt wird).
# shellcheck disable=SC2016
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)"'

# Upstream: OpenTakeoff, gepinnt auf ein Release (Tag -> Commit).
UPSTREAM_SLUG="Kentucky-ai/opentakeoff"
APP_REF="v1.0.43"
APP_COMMIT="15e917fe9cf3948cb01072b7b21b91604d006820"

WEB_PORT=8080                        # nginx im Container (0.0.0.0), aus dem LAN erreichbar
BACKEND_PORT=8765                    # Upstream-local_server, NUR 127.0.0.1
CT_ASSET_DIR="/root/opentakeoff-assets"
SETUP_LOG="/var/log/opentakeoff-setup.log"
CREDS_FILE="/root/opentakeoff-zugang.txt"
WEBUI_USER="admin"

# Dateien aus deploy/, die der Host laedt und in den Container schiebt.
ASSETS=(
	inner.sh
	nginx-opentakeoff.conf
	opentakeoff.service
	start-opentakeoff.sh
)

DEFAULT_CORES=4
DEFAULT_MEMORY=4096
DEFAULT_DISK=16
DEFAULT_WEB_PORT=8080
DEFAULT_STORAGE=""                 # leer = automatisch (Rangliste in choose_storage)
DEFAULT_BRIDGE=""                  # leer = erste vmbrX aus /etc/network/interfaces
INTERFACES_FILE="${OPENTAKEOFF_INTERFACES_FILE:-/etc/network/interfaces}"

CORES="$DEFAULT_CORES"
MEMORY="$DEFAULT_MEMORY"
DISK="$DEFAULT_DISK"
STORAGE="$DEFAULT_STORAGE"
BRIDGE="$DEFAULT_BRIDGE"
CT_IP=""
CT_GW=""
APP_VERSION_ARG=""
FORCE_ID=""
MODE="install"
FORCE="0"
ASSUME_YES="0"
LOG_LINES="80"
TRACE="${OPENTAKEOFF_TRACE:-0}"

CTID=""
IP=""
STORAGE_CHOSEN=""
STORAGE_TYPE=""
INSTALLER_SHA=""
WEBUI_PASSWORD=""

# ----------------------------------------------------------------- Farben
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
	C_RESET=$'\033[0m'
	C_BOLD=$'\033[1m'
	C_GREEN=$'\033[32m'
	C_YELLOW=$'\033[33m'
	C_RED=$'\033[31m'
	C_BLUE=$'\033[36m'
else
	C_RESET="" C_BOLD="" C_GREEN="" C_YELLOW="" C_RED="" C_BLUE=""
fi

LOG_FILE="/tmp/${APP_ID}-install.log"
info() { printf '%s[i]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok() { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err() { printf '%s[X]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
header() {
	printf '\n%s%s>> %s%s\n' "$C_BOLD" "$C_BLUE" "$*" "$C_RESET"
}
die() {
	err "$*"
	exit 1
}

# ----------------------------------------------------------------- Hilfe
usage() {
	cat <<EOF
${C_BOLD}${APP_TITLE} – Proxmox-Installer v${APP_VERSION_INSTALLER}${C_RESET}

Erstellt einen LXC mit OpenTakeoff (Takeoff + Kalkulation + Angebote, lokal).

${C_BOLD}Einzeiler:${C_RESET}
  ${ONE_LINER}

${C_BOLD}Optionen:${C_RESET}
  --id <CTID>          Container-ID (Standard: naechste freie)
  --hostname <NAME>    Container-Hostname (Standard: ${CT_HOSTNAME})
  --cores <N>          vCPU-Kerne (Standard: ${DEFAULT_CORES})
  --memory <MB>        RAM in MB (Standard: ${DEFAULT_MEMORY})
  --disk <GB>          Disk in GB (Standard: ${DEFAULT_DISK})
  --storage <NAME>     Storage fuer rootfs (Standard: automatisch)
  --bridge <NAME>      Netzwerk-Bridge (Standard: erste vmbrX)
  --ip <CIDR>          statische IP statt DHCP (z. B. 192.168.178.50/24)
  --gateway <IP>       Gateway (Standard: x.x.x.1)
  --web-port <PORT>    Port der Web-UI (Standard: ${DEFAULT_WEB_PORT})
  --app-version <REF>  Tag/Branch/Commit oder "latest" (Standard: ${APP_REF})
  --webui-user <NAME>  Basic-Auth-Benutzer (Standard: ${WEBUI_USER})
  --force              vorhandenen Container ersetzen (loescht alle Daten)
  --yes, -y            Rueckfragen bejahen
  --update             Installation aktualisieren
  --uninstall          Container loeschen
  --status             Status, URL, Zugangsdaten
  --logs [N]           letzte N Dienst-Log-Zeilen (Standard: ${LOG_LINES})
  --help, -h           Diese Hilfe

${C_BOLD}Beispiele:${C_RESET}
  ${ONE_LINER} --id 214
  ${ONE_LINER} --memory 8192 --cores 6
  ${ONE_LINER} --update
  ${ONE_LINER} --update --app-version latest
  ${ONE_LINER} --status
  ${ONE_LINER} --logs 200
  OPENTAKEOFF_TRACE=1 ${ONE_LINER}   # volles Trace: /tmp/opentakeoff-trace.log

${C_BOLD}Nach der Installation:${C_RESET}
  Web-UI   http://<CONTAINER-IP>:${WEB_PORT}   (Basic Auth, Zugang siehe Summary)
  API      http://<CONTAINER-IP>:${WEB_PORT}/api/health
  Health ohne Anmeldung, alles andere nur mit Passwort.
EOF
}

# ----------------------------------------------------------------- Argumente
# Grube (bekannt): `bash -c "$(wget -qLO - URL)" --id 214` belegt $0 statt $1.
if [[ "${0:-}" == -* ]]; then
	set -- "$0" "$@"
fi
# `bash -c "..." -- --update` belegt $0 mit "--": der Trenner landet dann in $1.
if [ "${1:-}" = "--" ]; then
	shift
fi

need_value() { [ -n "${2:-}" ] || die "Option $1 erwartet einen Wert."; }
is_uint() { [[ "${2:-}" =~ ^[0-9]+$ ]]; }

while [ $# -gt 0 ]; do
	case "$1" in
	--) shift ;;
	--id) need_value "$1" "${2:-}"; FORCE_ID="$2"; shift 2 ;;
	--hostname) need_value "$1" "${2:-}"; CT_HOSTNAME="$2"; shift 2 ;;
	--cores) need_value "$1" "${2:-}"; CORES="$2"; shift 2 ;;
	--memory) need_value "$1" "${2:-}"; MEMORY="$2"; shift 2 ;;
	--disk) need_value "$1" "${2:-}"; DISK="$2"; shift 2 ;;
	--storage) need_value "$1" "${2:-}"; STORAGE="$2"; shift 2 ;;
	--bridge) need_value "$1" "${2:-}"; BRIDGE="$2"; shift 2 ;;
	--ip) need_value "$1" "${2:-}"; CT_IP="$2"; shift 2 ;;
	--gateway) need_value "$1" "${2:-}"; CT_GW="$2"; shift 2 ;;
	--web-port) need_value "$1" "${2:-}"; WEB_PORT="$2"; shift 2 ;;
	--app-version) need_value "$1" "${2:-}"; APP_VERSION_ARG="$2"; shift 2 ;;
	--webui-user) need_value "$1" "${2:-}"; WEBUI_USER="$2"; shift 2 ;;
	--force) FORCE="1"; shift ;;
	--yes | -y) ASSUME_YES="1"; shift ;;
	--update) MODE="update"; shift ;;
	--uninstall) MODE="uninstall"; shift ;;
	--status) MODE="status"; shift ;;
	--logs)
		MODE="logs"
		shift
		if is_uint "${1:-}" "${1:-}"; then LOG_LINES="$1"; shift; fi
		;;
	--help | -h) usage; exit 0 ;;
	*) err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
	esac
done

# Werte pruefen (frueh und mit klarer Meldung statt spaeterem pct-Fehler).
is_uint cores "$CORES" || die "--cores erwartet eine ganze Zahl (erhalten: '$CORES')."
is_uint memory "$MEMORY" || die "--memory erwartet eine ganze Zahl in MB (erhalten: '$MEMORY')."
is_uint disk "$DISK" || die "--disk erwartet eine ganze Zahl in GB (erhalten: '$DISK')."
is_uint "web-port" "$WEB_PORT" || die "--web-port erwartet eine ganze Zahl (erhalten: '$WEB_PORT')."
[ "$CORES" -ge 1 ] || die "--cores muss mindestens 1 sein."
[ "$MEMORY" -ge 2048 ] || die "--memory muss mindestens 2048 MB sein (Frontend-Build braucht ~1.3 GB Peak)."
[ "$DISK" -ge 10 ] || die "--disk muss mindestens 10 GB sein (Quellbaum + venv + node_modules)."
[ "$WEB_PORT" -ge 1 ] && [ "$WEB_PORT" -le 65535 ] || die "--web-port muss zwischen 1 und 65535 liegen."
if [ -n "$FORCE_ID" ]; then
	is_uint "id" "$FORCE_ID" && [ "$FORCE_ID" -ge 100 ] || die "--id erwartet eine Zahl ab 100 (erhalten: '$FORCE_ID')."
fi
[[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] ||
	die "--hostname darf nur Kleinbuchstaben, Ziffern und Bindestriche enthalten (erhalten: '$CT_HOSTNAME')."
[[ "$WEBUI_USER" =~ ^[A-Za-z0-9._-]{1,32}$ ]] ||
	die "--webui-user erlaubt nur Buchstaben, Ziffern, Punkt, Unterstrich, Bindestrich (erhalten: '$WEBUI_USER')."
if [ -n "$CT_IP" ]; then
	[[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "--ip erwartet CIDR, z. B. 192.168.178.50/24 (erhalten: '$CT_IP')."
fi

# ----------------------------------------------------------------- Trace
if [ "$TRACE" = "1" ]; then
	: >"$LOG_FILE" 2>/dev/null || true
	exec {TRACE_FD}>>"$LOG_FILE"
	BASH_XTRACEFD="$TRACE_FD"
	PS4='+ (${BASH_SOURCE##*/}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'
	set -x
fi

# ----------------------------------------------------------------- Fehlerkette
# set -E (errtrace) ist Pflicht: sonst feuert der ERR-Trap in Funktionen nicht.
print_diagnostics() {
	local status=""
	err "--- pct status ---"
	if [ -n "$CTID" ] && pct status "$CTID" >/dev/null 2>&1; then
		status="$(pct status "$CTID" 2>/dev/null | awk '{print $2}')"
		err "Container $CTID: ${status:-unbekannt}"
		if [ "$status" = "running" ]; then
			err "--- Setup-Log im Container ($SETUP_LOG, letzte 80 Zeilen) ---"
			timeout 30 pct exec "$CTID" -- tail -n 80 "$SETUP_LOG" >&2 2>/dev/null || err "(Setup-Log nicht lesbar)"
			err "--- journalctl -u $SERVICE_NAME (letzte 40 Zeilen) ---"
			timeout 30 pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 2>/dev/null || err "(journal nicht lesbar)"
			err "--- Tool-Logs (letzte 15 Zeilen je Datei) ---"
			timeout 30 pct exec "$CTID" -- bash -c 'for f in /var/log/opentakeoff-*.log; do [ -s "$f" ] && { echo "## $f"; tail -n 15 "$f"; }; done' >&2 2>/dev/null || true
		fi
	else
		err "(Container noch nicht angelegt oder ID unbekannt)"
	fi
	err "--- Installer-Log: $LOG_FILE ---"
}

on_error() {
	local code=$? line=$1 frame i=0
	trap - ERR
	err ""
	err "Abbruch: Exit-Code $code in Zeile $line."
	err "Befehl:  ${BASH_COMMAND}"
	while frame="$(caller "$i" 2>/dev/null)"; do
		err "Aufrufer: $frame"
		i=$((i + 1))
	done
	print_diagnostics
	err ""
	err "Naechste Schritte:"
	err "  1) Obige Logs pruefen – Setup-Log, journalctl und Tool-Logs zeigen die Ursache."
	if [ "$MODE" != "install" ] || [ "$FORCE" = "1" ]; then
		err "  2) Erneut versuchen:  ${ONE_LINER} --update${FORCE_ID:+ --id $FORCE_ID}"
	else
		err "  2) Erneut versuchen:  ${ONE_LINER}${FORCE_ID:+ --id $FORCE_ID} --force"
	fi
	err "  3) Volles Trace (jeder Befehl mit Exit-Code):"
	err "     OPENTAKEOFF_TRACE=1 ${ONE_LINER}${FORCE_ID:+ --id $FORCE_ID}"
	err "     Trace: /tmp/opentakeoff-trace.log (Host), /root/opentakeoff-trace.log (Container)"
	err "  4) Log anzeigen:      ${ONE_LINER} --logs${FORCE_ID:+ --id $FORCE_ID}"
	exit "$code"
}
trap 'on_error $? $LINENO' ERR

# ----------------------------------------------------------------- Helfer
need_root() {
	[ "$(id -u)" -eq 0 ] || die "Dieses Skript muss als root auf dem Proxmox-Host ausgefuehrt werden."
}

need_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "Benoetigter Befehl fehlt: $1 (laeuft das Skript auf dem Proxmox-Host?)"
}

confirm() {
	# confirm "Frage" -> Exit 0 = ja. Ohne Terminal braucht es --yes.
	# /dev/tty kann existieren und trotzdem nicht lesbar sein -> erst LESEN.
	local answer=""
	[ "$ASSUME_YES" = "1" ] && return 0
	if [ ! -e /dev/tty ]; then
		err "Kein Terminal fuer eine Rueckfrage vorhanden – bitte '--yes' anhaengen."
		return 1
	fi
	printf '%s [j/N]: ' "$1" >&2
	if ! IFS= read -r answer </dev/tty 2>/dev/null; then
		err ""
		err "Kein Terminal fuer eine Rueckfrage vorhanden – bitte '--yes' anhaengen."
		return 1
	fi
	[[ "$answer" =~ ^[JjYy]$ ]]
}

# Host-Architektur – Template-Arch MUSS zum Host passen (arm64-Grube).
host_arch() {
	local arch
	arch="$(dpkg --print-architecture 2>/dev/null || echo "")"
	case "$arch" in
	amd64 | arm64) echo "$arch" ;;
	"")
		case "$(uname -m)" in
		x86_64) echo amd64 ;;
		aarch64 | arm64) echo arm64 ;;
		*) echo amd64 ;;
		esac
		;;
	*) echo "$arch" ;;
	esac
}

# Naechste freie ID – CT- und VM-IDs teilen sich einen Nummernkreis.
find_free_id() {
	# ALLE belegten IDs sammeln. `pct list`/`qm list` zeigen nur den lokalen
	# Node; deshalb zusaetzlich das Cluster-Verzeichnis /etc/pve/{lxc,qemu-server}
	# lesen (dort liegt jede Config als <ID>.conf, auch von anderen Nodes).
	# Live-Fund 2026-12-08: trotz belegter CT 106 wurde 106 als "frei"
	# gemeldet -> pct create brach mit "already exists" ab.
	local used id
	used="$(
		{
			pct list 2>/dev/null | awk 'NR>1 {print $1}'
			qm list 2>/dev/null | awk 'NR>1 {print $1}'
			ls -1 "${OPENTAKEOFF_PVE_DIR:-/etc/pve}/lxc" 2>/dev/null | sed -n 's/^\([0-9]\+\)\.conf$/\1/p'
			ls -1 "${OPENTAKEOFF_PVE_DIR:-/etc/pve}/qemu-server" 2>/dev/null | sed -n 's/^\([0-9]\+\)\.conf$/\1/p'
		} | grep -E '^[0-9]+$' | sort -u || true
	)"
	for id in $(seq 100 999999); do
		if ! grep -qx "$id" <<<"$used"; then
			echo "$id"
			return 0
		fi
	done
	return 1
}

ct_exists() { pct status "$1" >/dev/null 2>&1; }
ct_is_running() { [ "$(pct status "$1" 2>/dev/null | awk '{print $2}')" = "running" ]; }

# Gehoert der Container zu OpenTakeoff? Geprueft wird der Hostname in der
# CT-Config (unser Installer setzt ihn immer auf $CT_HOSTNAME). Grund: der
# Installer darf NIEMALS einen fremden Container loeschen - nach dem Live-Vorfall
# vom 2026-12-08 (CT 106 wurde durch ein fehlerhaftes Aufraeumen zerstoert)
# laeuft JEDE Loeschung ueber diese Pruefung.
ct_is_ours() {
	local id="$1" hn
	[ -n "$id" ] || return 1
	ct_exists "$id" || return 1
	hn="$(pct config "$id" 2>/dev/null | awk -F': *' '/^hostname:/ {print $2; exit}')"
	[ "$hn" = "$CT_HOSTNAME" ] || [ "$hn" = "$APP_ID" ]
}

# Container anhand des Namens finden. `pct list`-Spalten variieren (Lock-Spalte
# meist leer) -> Name steht IMMER zuletzt. Fallback: hostname aus der CT-Config.
find_ct_id() {
	local line id name
	while read -r line; do
		[ -n "$line" ] || continue
		id="$(awk '{print $1}' <<<"$line")"
		name="$(awk '{print $NF}' <<<"$line")"
		if [ "$name" = "$CT_HOSTNAME" ] || [ "$name" = "$APP_ID" ]; then
			echo "$id"
			return 0
		fi
	done < <(pct list 2>/dev/null | tail -n +2 || true)
	while read -r id _; do
		[ -n "$id" ] || continue
		if pct config "$id" 2>/dev/null | grep -qx "hostname: $CT_HOSTNAME"; then
			echo "$id"
			return 0
		fi
	done < <(pct list 2>/dev/null | tail -n +2 || true)
	return 1
}

# --id gewinnt, sonst Suche. Gibt die ID auf stdout zurueck (fuer $(...)).
locate_ct() {
	if [ -n "$FORCE_ID" ]; then
		ct_exists "$FORCE_ID" || die "Container $FORCE_ID existiert nicht (pct list pruefen)."
		echo "$FORCE_ID"
		return 0
	fi
	find_ct_id || die "Kein ${APP_TITLE}-Container (Hostname '$CT_HOSTNAME') gefunden – bei abweichendem Namen --id setzen."
}

# pct exec auf gestopptem CT -> Exit 255: Verwaltungspfade starten selbst.
ensure_ct_running() {
	local id="$1" i
	if ! ct_is_running "$id"; then
		info "Container $id ist gestoppt – starte ihn ..."
		pct start "$id" || die "pct start $id fehlgeschlagen."
		for i in $(seq 1 60); do
			sleep 1
			ct_is_running "$id" && break
		done
		ct_is_running "$id" || die "Container $id startet nicht (Timeout 60 s) – Diagnose: pct start $id"
		ok "Container $id laeuft."
	fi
	return 0
}

# || true IN die Substitution: pct exec Exit != 0 unter pipefail.
ct_ip() {
	local ip
	ip="$(timeout 20 pct exec "$1" -- hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)"
	echo "$ip"
}

wait_ct_network() {
	local id="$1" i
	info "Warte auf Netz im Container (DHCP) ..."
	for i in $(seq 1 90); do
		if [ -n "$(ct_ip "$id")" ]; then
			ok "Container hat eine IPv4-Adresse."
			return 0
		fi
		sleep 1
	done
	return 1
}

# Nameserver des Hosts (erste zwei Nicht-Loopback) + oeffentliche als Anker.
host_nameservers() {
	local ns
	ns="$(awk '/^nameserver/ && $2 !~ /^127\./ && $2 != "::1" {print $2}' /etc/resolv.conf 2>/dev/null | head -n 2 || true)"
	# shellcheck disable=SC2086  # Worttrennung ist hier gewollt
	printf '%s\n' $ns 1.1.1.1 8.8.8.8 | awk '!seen[$0]++' | head -n 3
}

dns_probe() {
	# DREI Erfolge in Folge verlangen: ein einzelner getent-Erfolg winkt
	# wackeligem DNS durch.
	local id="$1" i ok_count=0
	for i in 1 2 3; do
		if timeout 15 pct exec "$id" -- getent hosts deb.debian.org >/dev/null 2>&1; then
			ok_count=$((ok_count + 1))
		else
			ok_count=0
		fi
	done
	[ "$ok_count" -ge 3 ]
}

verify_ct_dns() {
	local id="$1" ns_list
	if dns_probe "$id"; then
		ok "DNS im Container funktioniert (3/3 Aufloesungen)."
		return 0
	fi
	warn "DNS im Container ist defekt oder instabil – setze Fallback-Nameserver ..."
	ns_list="$(host_nameservers)"
	timeout 20 pct exec "$id" -- bash -c "printf '%s\n' $ns_list > /etc/resolv.conf; chmod 0644 /etc/resolv.conf" || true
	pct set "$id" --nameserver "$ns_list" 2>/dev/null || warn "pct set --nameserver fehlgeschlagen (fortgesetzt)."
	if dns_probe "$id"; then
		ok "DNS funktioniert jetzt (Nameserver: $(tr '\n' ' ' <<<"$ns_list"))."
		return 0
	fi
	err "DNS im Container funktioniert auch mit Fallback-Nameservern nicht."
	err "Diagnose:"
	timeout 20 pct exec "$id" -- cat /etc/resolv.conf >&2 2>/dev/null || true
	timeout 20 pct exec "$id" -- ip -4 addr show >&2 2>/dev/null || true
	timeout 20 pct exec "$id" -- ip -4 route show >&2 2>/dev/null || true
	die "Netzwerk/DNS im Container pruefen (DHCP, Bridge, Firewall des Hosts)."
}

# Template arch-korrekt waehlen. Python 3.12 kommt per uv dazu -> Debian 13.
template_pattern() { echo "debian-13-standard[_0-9.-]*_${1}\.tar\.zst"; }

# Storages, die ueberhaupt Templates halten koennen (Content vztmpl).
# WICHTIG (Live-Fund ProxSmartHome 2026-12-08): der rootfs-Storage ist oft ein
# LVM-Thin-Pool ("local-lvm"), und der kann KEINE Templates halten -
# `pct create local-lvm:vztmpl/...` bricht mit
# "lvm name 'vztmpl/...' contains illegal characters" ab. Templates liegen
# typischerweise auf einem dir-Storage wie "local".
template_storages() {
	local raw
	raw="$(pvesm status --content vztmpl 2>/dev/null || true)"
	[ -n "$raw" ] || return 0
	awk 'NR == 1 { next } NF >= 3 && $3 == "active" { print $1 }' <<<"$raw"
}

# Erster Storage mit vztmpl-Content; "local" gewinnt, sonst der erste Treffer.
pick_template_storage() {
	local list first=""
	list="$(template_storages)"
	[ -n "$list" ] || return 1
	while IFS= read -r st; do
		[ -n "$st" ] || continue
		[ -z "$first" ] && first="$st"
		[ "$st" = "local" ] && { echo "local"; return 0; }
	done <<<"$list"
	echo "$first"
}

find_template() {
	local arch="$1" pattern name st
	pattern="$(template_pattern "$arch")"
	# `pveam list` druckt NAME + SIZE: Dateiname per grep -oE holen, sonst
	# liefert awk '{print $NF}' "123.93MB" und pct create scheitert.
	while IFS= read -r st; do
		[ -n "$st" ] || continue
		name="$(pveam list "$st" 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
		if [ -n "$name" ]; then
			echo "cache:${st}:${name}"
			return 0
		fi
	done <<<"$(template_storages)"
	name="$(pveam available 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
	if [ -n "$name" ]; then
		echo "download:${name}"
		return 0
	fi
	return 1
}

template_diagnosis() {
	err "Diagnose:"
	err "  Host-Architektur: $(uname -m) (Template-Arch: $1)"
	err "  Storages mit Content vztmpl:"
	template_storages 2>/dev/null | sed 's/^/    /' >&2 || err "    (keiner!)"
	err "  pveam available | grep debian-13 :"
	pveam available 2>/dev/null | grep -i 'debian-13' | head -n 5 >&2 || true
	err "Bitte pruefen: pveam update; Storage mit Content 'vztmpl' vorhanden?"
}

provide_template() {
	local arch="$1" where name stor tpl_storage
	# info/ok hier nach stderr: der Aufrufer haengt das Ergebnis an $(...).
	info "Suche Debian-13-Template fuer $arch ..." >&2
	pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – fahre mit dem vorhandenen Katalog fort." >&2
	tpl_storage="$(pick_template_storage || true)"
	[ -n "$tpl_storage" ] || {
		err "Kein Storage mit Content 'vztmpl' gefunden – dort muessen Templates liegen."
		template_diagnosis "$arch"
		exit 1
	}
	where="$(find_template "$arch" || true)"
	[ -n "$where" ] || {
		err "Kein Debian-13-Template fuer $arch verfuegbar."
		template_diagnosis "$arch"
		exit 1
	}
	case "$where" in
	cache:*)
		stor="$(cut -d: -f2 <<<"$where")"
		name="$(cut -d: -f3 <<<"$where")"
		ok "Template bereits im Cache: $name (Storage ${stor})." >&2
		;;
	download:*)
		name="${where#download:}"
		info "Lade Template aus dem Katalog nach ${tpl_storage}: $name" >&2
		if ! pveam download "$tpl_storage" "$name"; then
			err "pveam download ${tpl_storage} $name fehlgeschlagen."
			template_diagnosis "$arch"
			exit 1
		fi
		ok "Template geladen: $name (Storage ${tpl_storage})." >&2
		stor="$tpl_storage"
		;;
	*)
		stor="$tpl_storage"
		name="$where"
		;;
	esac
	# "<storage>:vztmpl/<datei>" – der Aufrufer baut daraus den pct-create-Pfad.
	echo "${stor}:vztmpl/${name}"
}

# ----------------------------------------------------------------- Storage-Wahl
# "Name Typ Verfuegbar(GB)" aller AKTIVEN Storages mit rootfs-Content.
#
# `pvesm status`-Formate (alle drei muessen funktionieren):
#   PVE 9:  "  145.00 GiB    7.64%"   -> Groesse = 2 Felder, % klebt am Wert
#   PVE 8:  "  145.00 GiB"            -> Groesse = 2 Felder, kein %
#   alt:    "  155692564480"           -> Bytes in EINEM Feld
#
# Strategie: die Felder von hinten durchgehen und das erste Paar finden, das
# wie "ZAHL EINHEIT" aussieht; ein %-Feld wird uebersprungen. Findet sich kein
# solches Paar, gilt das letzte Feld (ohne %) als Byte-Wert.
# Live-Fund ProxSmartHome (PVE 9.1): "145.00 GiB 7.64%" wurde vorher als
# 0.0 GB gelesen, weil die Einheit nicht mehr allein stand.
storage_table() {
	local raw
	raw="$(pvesm status --content rootdir 2>/dev/null || true)"
	[ -n "$raw" ] || return 0
	# LC_ALL=C: der Punkt muss Dezimaltrenner sein, sonst liefert ein deutsches
	# Locale "145,0" und `sort -k2,2n` vergleicht als Text -> falscher Storage.
	LC_ALL=C awk '
		function to_gb(v,  u, n) {
			n = v + 0
			u = v
			gsub(/[0-9.,]/, "", u)
			u = toupper(u)
			if (u == "") return n / 1073741824      # reine Bytes
			if (u ~ /^K/) return n / 1048576
			if (u ~ /^M/) return n / 1024
			if (u ~ /^G/) return n
			if (u ~ /^T/) return n * 1024
			if (u ~ /^P/) return n / 1048576
			return n / 1073741824
		}
		# Ist Feld i eine Groesse MIT Einheit ("145.00GiB")?
		function glued(i,   f, u) {
			f = $i
			if (f !~ /^[0-9]+([.][0-9]+)?[KMGTPE]i?B?$/) return 0
			return 1
		}
		function is_unit(i,  f) {
			f = $i
			return (f ~ /^[KMGTPE]i?B?$/)
		}
		function is_num(i,  f) {
			f = $i
			return (f ~ /^[0-9]+([.][0-9]+)?$/)
		}
		NR == 1 { next }
		$1 == "Name" { next }
		NF >= 3 && $3 == "active" {
			val = ""
			# Groesse von hinten bestimmen. Drei Formen:
			#   a) "... 60.00 GiB 40.00"   (% als eigene Spalte: Einheit steht VOR der Zahl)
			#   b) "... 60.00 GiB  7.64%"  (% klebt am Wert)
			#   c) "... 60.00 GiB"         (PVE 8)
			nf = NF
			if ($nf ~ /%$/) { nf-- }                       # b) Prozentfeld abstreifen
			if (nf >= 2 && is_unit(nf) && is_num(nf - 1)) {
				val = $(nf - 1) $nf                    # c)/b) Zahl + Einheit
			} else if (nf >= 3 && is_num(nf) && is_unit(nf - 1) && is_num(nf - 2)) {
				val = $(nf - 2) $(nf - 1)              # a) Zahl + Einheit, % dahinter
			} else if (nf >= 1 && glued(nf)) {
				val = $nf                              # "60.00GiB" zusammengeklebt
			} else if (nf >= 1 && is_num(nf)) {
				val = $nf                              # reine Bytes
			}
			if (val == "") next
			printf "%s %s %.1f\n", $1, $2, to_gb(val)
		}
	' <<<"$raw"
}

# Gibt "Name|Typ|VerfuegbarGB" des gewaehlten Storages zurueck.
choose_storage() {
	local table="$1"
	# ${STORAGE:-} statt $STORAGE: unter `set -u` wuerde eine nicht gesetzte
	# Variable das Script ohne Fehlermeldung abbrechen.
	if [ -n "${STORAGE:-}" ]; then
		if awk -v w="$STORAGE" '$1 == w { print $1 "|" $2 "|" $3; found = 1 } END { exit !found }' <<<"$table"; then
			return 0
		fi
		err "Storage '$STORAGE' ist nicht aktiv oder unterstuetzt keine Container-Disks (Content 'rootdir')."
		err "Verfuegbar sind:"
		if [ -n "$table" ]; then
			awk '{ printf "    %s (%s, %.1f GB frei)\n", $1, $2, $3 }' <<<"$table" >&2
		else
			err "    (keine – pvesm status pruefen)"
		fi
		return 1
	fi
	[ -n "$table" ] || return 1
	# Rangliste: 1 lvmthin · 2 zfspool · 3 lvm · 4 zfs · 5 dir (sonstige) ·
	# 6 dir "local" (Host-Root-Platte) · 7 sonst. Zu wenig Platz -> hinten an.
	# Gleicher Rang: groesster freier Platz gewinnt.
	# LC_ALL=C fuer JEDEN awk/sort-Schritt: sonst kommt "-145,0" heraus und
	# der Vergleich $3 < need+1 scheitert (Komma statt Punkt).
	LC_ALL=C awk -v need="$DISK" '
		function rank(name, type) {
			if (type == "lvmthin") return 1
			if (type == "zfspool") return 2
			if (type == "lvm") return 3
			if (type == "zfs") return 4
			if (type == "dir" && name != "local") return 5
			if (type == "dir") return 6
			return 7
		}
		NF < 3 { next }                       # Leerzeilen/Header
		$1 == "Name" { next }                 # Kopfzeile (falls mitgegeben)
		{ r = rank($1, $2); if ($3 < need + 1) r += 100; printf "%d %.1f %s|%s|%s\n", r, -$3, $1, $2, $3 }
	' <<<"$table" | LC_ALL=C sort -k1,1n -k2,2n | awk 'NR == 1 { sub(/^[^ ]+ [^ ]+ /, ""); print }'
}

detect_bridge() {
	local b
	b="$(awk '/^auto[ \t]+vmbr[0-9]+/ { print $2; exit }' "$INTERFACES_FILE" 2>/dev/null || true)"
	[ -n "$b" ] || b="$(grep -o -E 'vmbr[0-9]+' "$INTERFACES_FILE" 2>/dev/null | head -n1 || true)"
	echo "${b:-vmbr0}"
}

# ----------------------------------------------------------------- GitHub
github_ref_sha() {
	local repo="$1" ref="$2" sha=""
	sha="$(curl -fsSL --max-time 15 "https://api.github.com/repos/${repo}/commits/${ref}" 2>/dev/null \
		| grep -o -E '"sha": *"[0-9a-f]{40}"' | head -n1 | grep -o -E '[0-9a-f]{40}' || true)"
	echo "$sha"
}

github_latest_tag() {
	curl -fsSL --max-time 15 "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/latest" 2>/dev/null \
		| grep -o -E '"tag_name": *"[^"]+"' | head -n1 | sed -E 's/.*: *"([^"]*)"/\1/' || true
}

# Setzt APP_REF (Anzeige) und APP_COMMIT (Checkout). Ohne --app-version gelten
# die Pins oben. Schlaegt die API fehl, loest git im Container den Ref selbst auf.
resolve_app_ref() {
	local ref="$APP_REF" sha=""
	[ -n "$APP_VERSION_ARG" ] || return 0
	ref="$APP_VERSION_ARG"
	if [ "$ref" = "latest" ]; then
		ref="$(github_latest_tag)"
		[ -n "$ref" ] || die "Konnte das neueste OpenTakeoff-Release nicht ermitteln (GitHub-API) – Tag direkt angeben, z. B. --app-version v1.0.43."
	fi
	[ "$ref" = "$APP_REF" ] && return 0
	APP_REF="$ref"
	if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
		APP_COMMIT="$ref"
		return 0
	fi
	sha="$(github_ref_sha "$UPSTREAM_SLUG" "$ref")"
	APP_COMMIT="${sha:-$ref}"
}

# Dateien aus diesem Repo laden. Gegen Raw-CDN-Lag gehaertet:
# 1) frisch mit Cache-Buster, 2)+3) gepinnt auf den Commit-SHA.
fetch_url_ok() {
	local url="$1" target="$2" tmp
	tmp="$(mktemp)"
	if curl -fsSL --connect-timeout 15 --max-time 90 "$url" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
		case "$target" in
		*.sh) head -n1 "$tmp" | grep -q '^#!' || { rm -f "$tmp"; return 1; } ;;
		esac
		mv "$tmp" "$target"
		return 0
	fi
	rm -f "$tmp"
	return 1
}

fetch_assets() {
	local dir="$1" name base attempt url
	install -d -m 0700 "$dir"
	if [ -z "$INSTALLER_SHA" ]; then
		INSTALLER_SHA="$(github_ref_sha "$REPO_SLUG" "$BRANCH")"
		INSTALLER_SHA="${INSTALLER_SHA:-$BRANCH}"
	fi
	for name in "${ASSETS[@]}"; do
		base="$REPO_RAW/$INSTALLER_SHA/deploy/$name"
		for attempt in 1 2 3; do
			url="$base"
			if [ "$attempt" = "1" ]; then url="${base}?cb=$(date +%s)-$$"; fi
			# shellcheck disable=SC2086  # kein Wort-Splitting gewuenscht: url ist gequotet
			if fetch_url_ok "$url" "$dir/$name"; then break; fi
			if [ "$attempt" -lt 3 ]; then sleep 2; fi
		done
		if [ ! -s "$dir/$name" ]; then
			err "Download fehlgeschlagen: deploy/$name"
			err "URL: $base"
			err "Bitte Internet-/DNS-Verbindung des Proxmox-Hosts pruefen."
			return 1
		fi
	done
	ok "Installationsdateien geladen (${#ASSETS[@]} Dateien, Installer-Repo @ ${INSTALLER_SHA:0:12})."
}

push_assets() {
	local id="$1" dir="$2" name
	pct exec "$id" -- mkdir -p -m 0700 "$CT_ASSET_DIR"
	for name in "${ASSETS[@]}"; do
		pct push "$id" "$dir/$name" "$CT_ASSET_DIR/$name"
	done
}

run_inner() {
	local id="$1" mode="$2" mem="$3"
	pct exec "$id" -- env PORT="$WEB_PORT" BACKEND_PORT="$BACKEND_PORT" APP_COMMIT="$APP_COMMIT" \
		APP_VERSION="$APP_REF" MODE="$mode" MEMORY_MB="$mem" \
		WEBUI_USER="$WEBUI_USER" TRACE="$TRACE" LOG_FILE="$SETUP_LOG" ASSET_DIR="$CT_ASSET_DIR" \
		bash -c "set -o pipefail; bash $CT_ASSET_DIR/inner.sh 2>&1 | tee -a $SETUP_LOG"
}

# ----------------------------------------------------------------- Schritte
step_preflight() {
	header "Vorpruefung"
	need_root
	need_cmd pct
	# Testbarer Marker (Harness im User-Namespace kann /etc/pve nicht anlegen).
	[ -d "${OPENTAKEOFF_PVE_DIR:-/etc/pve}" ] || die "${OPENTAKEOFF_PVE_DIR:-/etc/pve} fehlt – das ist kein Proxmox-Host."
	need_cmd pveam
	need_cmd pvesm
	need_cmd curl
	ok "Proxmox-Host erkannt ($(pveversion 2>/dev/null | head -n1 || echo 'pveversion unbekannt'))."
	# mkdir -p, nicht install -d: install -d wuerde bei vorhandenem Verzeichnis
	# (z. B. /tmp) die Rechte aendern wollen und als Nicht-Besitzer scheitern.
	mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
	: >"$LOG_FILE" 2>/dev/null || true
}

step_resolve() {
	header "Version"
	resolve_app_ref
	ok "OpenTakeoff ${APP_REF} (Commit: ${APP_COMMIT:0:12})."
	if [ "$MODE" = "update" ]; then
		CTID="$(locate_ct)"
		if ! ct_is_ours "$CTID"; then
			err "Container $CTID gehoert NICHT zu OpenTakeoff (Hostname: $(pct config "$CTID" 2>/dev/null | awk -F': *' '/^hostname:/ {print $2; exit}' || echo unbekannt))."
			die "Update abgebrochen – falscher Container."
		fi
		ok "Ziel-Container: ${CTID}"
		return 0
	fi
	if [ -n "$FORCE_ID" ]; then
		if ct_exists "$FORCE_ID"; then
			if [ "$FORCE" != "1" ]; then
				die "Container $FORCE_ID existiert bereits – '--force' zum Ersetzen oder '--update' zum Aktualisieren."
			fi
			# Schutz: eine fremde ID niemals ueberschreiben.
			if ! ct_is_ours "$FORCE_ID"; then
				err "Container $FORCE_ID gehoert NICHT zu OpenTakeoff (Hostname: $(pct config "$FORCE_ID" 2>/dev/null | awk -F': *' '/^hostname:/ {print $2; exit}' || echo unbekannt))."
				err "Der Installer loescht grundsaetzlich keine fremden Container."
				err "Entweder eine freie ID waehlen (ohne --id) oder den Container bewusst selbst entfernen:"
				err "  pct destroy $FORCE_ID --purge"
				die "Container $FORCE_ID wurde nicht angetastet."
			fi
			warn "Container $FORCE_ID wird geloescht (--force) – alle Daten gehen verloren."
			confirm "Container $FORCE_ID wirklich loeschen?" || die "Abgebrochen."
			pct stop "$FORCE_ID" >/dev/null 2>&1 || true
			pct destroy "$FORCE_ID" --purge 2>/dev/null || pct destroy "$FORCE_ID"
			ok "Container $FORCE_ID geloescht."
		fi
		CTID="$FORCE_ID"
	else
		CTID="$(find_free_id)" || die "Keine freie Container-ID gefunden."
		local existing
		existing="$(find_ct_id || true)"
		if [ -n "$existing" ]; then
			warn "Es gibt bereits einen ${APP_TITLE}-Container ($existing)."
			if [ "$FORCE" = "1" ]; then
				confirm "Container $existing ersetzen (alle Daten gehen verloren)?" || die "Abgebrochen."
				pct stop "$existing" >/dev/null 2>&1 || true
				pct destroy "$existing" --purge 2>/dev/null || pct destroy "$existing"
				ok "Container $existing geloescht."
				CTID="$(find_free_id)" || die "Keine freie Container-ID gefunden."
			else
				die "Bitte '--update' (aktualisieren), '--force' (ersetzen) oder '--id <NEU>' waehlen."
			fi
		fi
	fi
	ok "Neuer Container: ${CTID} (Hostname: ${CT_HOSTNAME})."
}

step_storage() {
	header "Storage"
	local table choice
	table="$(storage_table)"
	if [ -z "$STORAGE" ]; then
		choice="$(choose_storage "$table" || true)"
		if [ -n "$choice" ]; then
			STORAGE="${choice%%|*}"
			STORAGE_TYPE="$(cut -d'|' -f2 <<<"$choice")"
			STORAGE_CHOSEN="${choice##*|}"
			ok "Storage automatisch: ${STORAGE} (${STORAGE_TYPE}, ${STORAGE_CHOSEN} GB frei)."
			return 0
		fi
		die "Kein Storage mit Content 'rootdir' und genug Platz gefunden – pvesm status pruefen oder --storage setzen."
	fi
	choice="$(choose_storage "$table")" || die "Storage '$STORAGE' ist nicht nutzbar."
	STORAGE_TYPE="$(cut -d'|' -f2 <<<"$choice")"
	STORAGE_CHOSEN="${choice##*|}"
	ok "Storage: ${STORAGE} (${STORAGE_TYPE}, ${STORAGE_CHOSEN} GB frei)."
}

step_create() {
	header "Container anlegen"
	local tpl arch memswap
	arch="$(host_arch)"
	# provide_template liefert bereits "<storage>:vztmpl/<datei>" (z. B.
	# local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst) - der Template-
	# Storage muss nicht der rootfs-Storage sein.
	tpl="$(provide_template "$arch")" || die "Kein passendes Debian-13-Template gefunden."
	# Swap = min(RAM, 2 GB): Build-Spikes und OCR-Laeufe brauchen Luft.
	memswap="$((MEMORY > 2048 ? 2048 : MEMORY))"
	local pct_args=(
		"$CTID" "$tpl"
		--hostname "$CT_HOSTNAME"
		--cores "$CORES"
		--memory "$MEMORY"
		--swap "$memswap"
		--rootfs "$STORAGE:$DISK"
		--unprivileged 1
		--features nesting=1
		--onboot 1
		--description "OpenTakeoff ${APP_REF} – Takeoff, Kalkulation und Angebote (${REPO_URL})"
	)
	if [ -n "$BRIDGE" ]; then
		if [ -n "$CT_IP" ]; then
			local gw="$CT_GW"
			[ -n "$gw" ] || gw="$(awk -F'[./]' '{printf "%s.%s.%s.1", $1, $2, $3}' <<<"$CT_IP")"
			pct_args+=(--net0 "name=eth0,bridge=${BRIDGE},ip=${CT_IP},gw=${gw},firewall=0")
		else
			pct_args+=(--net0 "name=eth0,bridge=${BRIDGE},ip=dhcp,firewall=0")
		fi
	fi
	# Letzte Absicherung: die ID MUSS frei sein. find_free_id kann daneben
	# liegen (parallele Anlage, gelockte CTs, anderes Node) - dann bricht der
	# Lauf VOR pct create ab, statt in eine bestehende ID zu schreiben.
	if ct_exists "$CTID"; then
		err "Container ${CTID} existiert bereits (waehrend des Laufs angelegt?)."
		err "Bitte eine andere ID waehlen: ${ONE_LINER} --id <NEU>"
		die "Container-ID ${CTID} ist belegt."
	fi
	info "pct create ${CTID} (${CORES} vCPU, ${MEMORY} MB RAM, ${DISK} GB Disk, ${STORAGE}) ..."
	if ! pct create "${pct_args[@]}"; then
		err "pct create fehlgeschlagen (Template ${tpl}, rootfs ${STORAGE})."
		# NIEMALS blind loeschen: existierte der Container schon VOR pct create,
		# gehoert er jemand anderem (Live-Fall 2026-12-08: CT 106 wurde
		# geloescht, obwohl pct create ihn gar nicht angelegt hatte).
		# Aufgeraeumt wird nur, was nachweislich dieser Lauf erzeugt hat:
		# pct create hat den Container mit UNSEREM Hostnamen angelegt und wir
		# haben bestaetigt, dass die ID davor frei war (siehe oben).
		if ct_is_ours "$CTID"; then
			warn "Raeume von diesem Lauf angelegten Container ${CTID} auf ..."
			pct stop "$CTID" >/dev/null 2>&1 || true
			pct destroy "$CTID" --purge 2>/dev/null || pct destroy "$CTID" 2>/dev/null ||
				warn "Konnte ${CTID} nicht aufraeumen - bitte manuell: pct destroy ${CTID} --purge"
		else
			warn "Container ${CTID} gehoert nicht zu diesem Lauf - wird NICHT geloescht."
		fi
		die "Container ${CTID} wurde nicht angelegt."
	fi
	ok "Container ${CTID} angelegt."

	# pct create --start kann bei Spawn-Fehler trotzdem Exit 0 liefern (arm64-Grube):
	# der Start scheitert dann erst hier, meist an einer falschen Template-Arch.
	if ! pct start "$CTID"; then
		err "pct start ${CTID} fehlgeschlagen."
		err "Haeufigste Ursache: Template-Architektur passt nicht zum Host ($(uname -m))."
		err "Template im Cache: $(pveam list local 2>/dev/null | grep -oE 'debian-13-standard[^ ]*' | tr '\n' ' ' || true)"
		die "Container ${CTID} startet nicht."
	fi
	local i
	for i in $(seq 1 20); do
		sleep 1
		ct_is_running "$CTID" && break
	done
	if ! ct_is_running "$CTID"; then
		err "Container ${CTID} laeuft nach dem Start nicht (Status: $(pct status "$CTID" 2>/dev/null || echo unbekannt))."
		err "Haeufigste Ursache: Template-Architektur passt nicht zum Host ($(uname -m))."
		pct config "$CTID" >&2 2>/dev/null || true
		die "Container ${CTID} startet nicht."
	fi
	ok "Container ${CTID} laeuft."
}

step_wait_net() {
	header "Netzwerk"
	if [ -z "$BRIDGE" ]; then
		BRIDGE="$(detect_bridge)"
		ok "Bridge: ${BRIDGE}"
		pct set "$CTID" --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp,firewall=0" ||
			die "Netzwerk konnte nicht gesetzt werden (Bridge ${BRIDGE})."
		# A && B || C verkettet falsch: bei Erfolg von B laeuft C trotzdem, wenn B
		# Exit != 0 liefert. Deshalb explizit trennen.
		if ! pct reboot "$CTID" >/dev/null 2>&1; then
			pct stop "$CTID" >/dev/null 2>&1 || true
			sleep 3
			pct start "$CTID" || die "Container ${CTID} startet nach der Netzwerkaenderung nicht."
		fi
	fi
	wait_ct_network "$CTID" || {
		err "Keine IPv4-Adresse nach 90 s – Diagnose im Container:"
		timeout 20 pct exec "$CTID" -- ip -4 addr show >&2 2>/dev/null || true
		timeout 20 pct exec "$CTID" -- ip -4 route show >&2 2>/dev/null || true
		timeout 20 pct exec "$CTID" -- cat /etc/resolv.conf >&2 2>/dev/null || true
		die "Netzwerk im Container funktioniert nicht (DHCP/Bridge pruefen)."
	}
	verify_ct_dns "$CTID"
	IP="$(ct_ip "$CTID")"
	ok "Container-IP: ${IP}"
}

step_install() {
	header "OpenTakeoff installieren"
	local dir
	dir="$(mktemp -d)"
	# Kein trap RETURN: RETURN-Traps gelten funktionsweit und kollidieren mit
	# dem ERR-Trap. Aufraeumen explizit an jedem Ausgang.
	if ! fetch_assets "$dir"; then
		rm -rf "$dir"
		die "Installationsdateien konnten nicht geladen werden."
	fi
	if ! push_assets "$CTID" "$dir"; then
		rm -rf "$dir"
		die "Dateien konnten nicht in den Container kopiert werden."
	fi
	rm -rf "$dir"
	ok "Assets im Container: ${CT_ASSET_DIR}"
	info "In-Container-Setup laeuft (apt, Python 3.12, Node 22, React-Build) – das dauert 10-20 Minuten ..."
	if ! run_inner "$CTID" install "$MEMORY"; then
		err "In-Container-Setup fehlgeschlagen. Vollstaendige Ausgabe oben, Setup-Log im Container:"
		err "  pct exec ${CTID} -- tail -n 120 ${SETUP_LOG}"
		print_diagnostics
		die "Installation abgebrochen."
	fi
	ok "In-Container-Setup abgeschlossen."
}

step_configure() {
	header "Container-Einstellungen"
	pct set "$CTID" --onboot 1 || warn "onboot konnte nicht gesetzt werden."
	pct set "$CTID" --features nesting=1 || true
	# Firewall-Flag im CT entfernen (die App bringt Basic Auth mit, der Port soll
	# im LAN erreichbar sein). Der Wert wird aus der CT-Config gelesen und ohne
	# firewall=-Teil zurueckgeschrieben; scheitert das, bleibt es beim Default.
	local net0
	net0="$(pct config "$CTID" 2>/dev/null | awk '/^net0:/ {sub(/^net0: /, ""); print}' | sed -E 's/,?firewall=[01]//')"
	if [ -n "$net0" ]; then
		pct set "$CTID" --net0 "$net0" 2>/dev/null || warn "firewall=0 konnte nicht gesetzt werden (nicht kritisch)."
	fi
	ok "Container startet beim Boot (onboot=1)."
}

step_verify() {
	header "Verifikation"
	IP="$(ct_ip "$CTID")"
	[ -n "$IP" ] || die "Container-IP nicht ermittelbar – '--status' zeigt Details."
	local code i
	code=""
	for i in $(seq 1 30); do
		code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${IP}:${WEB_PORT}/api/health" 2>/dev/null || true)"
		[ "$code" = "200" ] && break
		sleep 2
	done
	if [ "$code" != "200" ]; then
		err "HTTP-Check auf http://${IP}:${WEB_PORT}/api/health lieferte ${code:-000} (erwartet 200)."
		err "--- Dienst im Container ---"
		timeout 30 pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -n 20 >&2 2>/dev/null || true
		err "--- nginx im Container ---"
		timeout 30 pct exec "$CTID" -- systemctl status nginx --no-pager -n 10 >&2 2>/dev/null || true
		die "Weboberflaeche antwortet nicht."
	fi
	ok "HTTP-Check: 200 auf http://${IP}:${WEB_PORT}/api/health"

	timeout 30 pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" ||
		die "Dienst $SERVICE_NAME ist nicht aktiv."
	timeout 30 pct exec "$CTID" -- systemctl is-active --quiet nginx ||
		die "nginx ist nicht aktiv."
	ok "Dienste aktiv: ${SERVICE_NAME}, nginx."
	timeout 30 pct exec "$CTID" -- systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null ||
		warn "Dienst ist nicht enabled (Neustart-sicher?) – systemctl enable $SERVICE_NAME im Container pruefen."
	# Zugangsdaten aus dem Container zuruecklesen (Source of Truth).
	WEBUI_PASSWORD="$(timeout 20 pct exec "$CTID" -- sed -n -E 's/^Passwort: //p' "$CREDS_FILE" 2>/dev/null | tail -n1 || true)"
	ok "Verifikation abgeschlossen."
}

summary() {
	local mem
	mem="$(pct config "$CTID" 2>/dev/null | awk '/^memory:/ {print $2}' || true)"
	printf '\n%s%s================================================================%s\n' "$C_BOLD" "$C_GREEN" "$C_RESET"
	printf '%s  %s ist bereit%s\n' "$C_BOLD$C_GREEN" "$APP_TITLE" "$C_RESET"
	printf '%s================================================================%s\n' "$C_GREEN" "$C_RESET"
	printf '  Container : %s (%s, unprivileged)\n' "$CTID" "$CT_HOSTNAME"
	printf '  Adresse   : http://%s:%s\n' "${IP:-<CT-IP>}" "$WEB_PORT"
	printf '  Version   : %s (%s)\n' "$APP_REF" "${APP_COMMIT:0:12}"
	printf '  Ressourcen: %s vCPU, %s MB RAM, %s GB Disk (%s)\n' "$CORES" "${mem:-$MEMORY}" "$DISK" "$STORAGE"
	printf '\n'
	printf '  Weboberflaeche (Basic Auth):\n'
	printf '    Benutzer : %s\n' "$WEBUI_USER"
	printf '    Passwort : %s\n' "${WEBUI_PASSWORD:-<siehe /root/opentakeoff-zugang.txt im CT>}"
	printf '\n'
	printf '  Beim Boot startet der Container automatisch (onboot=1),\n'
	printf '  Dienst und nginx sind enabled und Restart=always.\n'
	printf '\n'
	printf '  Verwalten:\n'
	printf '    Status  : %s --status\n' "$ONE_LINER"
	printf '    Logs    : %s --logs 200\n' "$ONE_LINER"
	printf '    Update  : %s --update\n' "$ONE_LINER"
	printf '    Loeschen: %s --uninstall\n' "$ONE_LINER"
	printf '\n'
	printf '  Daten (Projekte) liegen im Container unter /var/lib/opentakeoff/workspace.\n'
	printf '  KI-Funktionen: optional ueber ein Kentucky-AI-Konto im UI (nicht noetig fuer Takeoff/Kalkulation).\n'
	printf '%s================================================================%s\n' "$C_GREEN" "$C_RESET"
}

# ----------------------------------------------------------------- Modi
do_status() {
	CTID="$(locate_ct)"
	ensure_ct_running "$CTID"
	IP="$(ct_ip "$CTID")"
	printf '%s%s – Status%s\n' "$C_BOLD" "$APP_TITLE" "$C_RESET"
	printf '  Container : %s (%s)\n' "$CTID" "$(pct status "$CTID" 2>/dev/null | awk '{print $2}')"
	printf '  Adresse   : http://%s:%s\n' "${IP:-<keine IP>}" "$WEB_PORT"
	printf '  Version   : %s\n' "$(timeout 20 pct exec "$CTID" -- bash -c 'cat /opt/opentakeoff/.frontend-build 2>/dev/null | cut -c1-12' 2>/dev/null || echo unbekannt)"
	local svc nginx_state code
	svc="$(timeout 20 pct exec "$CTID" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
	nginx_state="$(timeout 20 pct exec "$CTID" -- systemctl is-active nginx 2>/dev/null || true)"
	code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${IP}:${WEB_PORT}/api/health" 2>/dev/null || true)"
	printf '  Dienst    : %s\n' "${svc:-unbekannt}"
	printf '  nginx     : %s\n' "${nginx_state:-unbekannt}"
	printf '  HTTP      : %s\n' "${code:-000}"
	printf '\n  Zugang:\n'
	timeout 20 pct exec "$CTID" -- cat "$CREDS_FILE" 2>/dev/null | sed 's/^/    /' || printf '    (Zugangsdatei %s fehlt)\n' "$CREDS_FILE"
}

do_update() {
	CTID="$(locate_ct)"
	ensure_ct_running "$CTID"
	wait_ct_network "$CTID" || die "Container hat keine IP – Netzwerk pruefen."
	verify_ct_dns "$CTID"
	IP="$(ct_ip "$CTID")"
	header "${APP_TITLE} aktualisieren (${APP_REF})"
	local dir
	dir="$(mktemp -d)"
	if ! fetch_assets "$dir"; then
		rm -rf "$dir"
		die "Installationsdateien konnten nicht geladen werden."
	fi
	if ! push_assets "$CTID" "$dir"; then
		rm -rf "$dir"
		die "Dateien konnten nicht in den Container kopiert werden."
	fi
	rm -rf "$dir"
	if ! run_inner "$CTID" update "$MEMORY"; then
		err "Update fehlgeschlagen – Setup-Log im Container: pct exec ${CTID} -- tail -n 120 ${SETUP_LOG}"
		print_diagnostics
		die "Update abgebrochen."
	fi
	step_verify
	summary
}

do_uninstall() {
	CTID="$(locate_ct)"
	if ! ct_is_ours "$CTID"; then
		err "Container $CTID gehoert NICHT zu OpenTakeoff (Hostname: $(pct config "$CTID" 2>/dev/null | awk -F': *' '/^hostname:/ {print $2; exit}' || echo unbekannt))."
		err "Der Installer loescht grundsaetzlich keine fremden Container."
		die "Container $CTID wurde nicht angetastet."
	fi
	printf 'Container %s (%s) wird mit allen Daten geloescht.\n' "$CTID" "$CT_HOSTNAME"
	confirm "Wirklich loeschen?" || die "Abgebrochen."
	pct stop "$CTID" >/dev/null 2>&1 || true
	pct destroy "$CTID" --purge 2>/dev/null || pct destroy "$CTID"
	ok "Container ${CTID} geloescht."
}

do_logs() {
	CTID="$(locate_ct)"
	ensure_ct_running "$CTID"
	header "Dienst-Log (letzte ${LOG_LINES} Zeilen)"
	timeout 30 pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n "$LOG_LINES" --no-pager 2>/dev/null ||
		die "journalctl im Container nicht lesbar."
}

# ----------------------------------------------------------------- Start
main() {
	case "$MODE" in
	status)
		need_root
		need_cmd pct
		do_status
		;;
	logs)
		need_root
		need_cmd pct
		do_logs
		;;
	uninstall)
		need_root
		need_cmd pct
		do_uninstall
		;;
	update)
		step_preflight
		step_resolve
		do_update
		;;
	install)
		step_preflight
		step_resolve
		step_storage
		step_create
		step_wait_net
		step_install
		step_configure
		step_verify
		summary
		;;
	*)
		die "Unbekannter Modus: $MODE"
		;;
	esac
}

main "$@"
