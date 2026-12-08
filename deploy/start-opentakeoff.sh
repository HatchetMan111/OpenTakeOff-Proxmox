#!/bin/bash
# =============================================================================
#  OpenTakeoff – Start-Wrapper des Dienstes (systemd ExecStart)
#
#  Warum ein Wrapper: der Upstream-Server bindet nur an 127.0.0.1 und prueft
#  den Host-Header gegen eine Allowlist (backend/local_mode.py:
#  OTP_LOCAL_ALLOWED_HOSTS, DNS-Rebinding-Schutz). nginx proxied aus dem LAN
#  und reicht Host/Origin unveraendert durch, damit im UI erzeugte Links auf
#  die echte LAN-Adresse zeigen. Deshalb muss die Allowlist die aktuelle
#  LAN-IP des Containers enthalten – die kann sich per DHCP aendern.
#
#  Der Wrapper laeuft als Dienst-Benutzer und darf /etc NICHT schreiben;
#  deshalb wird die Allowlist nur als Umgebungsvariable exportiert (die
#  EnvironmentFile-Werte von systemd bleiben unberuehrt).
# =============================================================================
set -Eeuo pipefail

APP_DIR="${APP_DIR:-/opt/opentakeoff}"
BACKEND_PORT="${BACKEND_PORT:-8765}"
# Der Quellbaum liegt unter $APP_DIR/source (inner.sh legt ihn dort ab).
SERVER_PY="$APP_DIR/source/backend/local_server.py"

log() { printf '[start] %s\n' "$*" >&2; }

# LAN-IPv4s des Containers (mehrstufig: hostname -I -> ip -4 addr).
container_ips() {
	local ips=""
	ips="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' || true)"
	if [ -z "$ips" ] && command -v ip >/dev/null 2>&1; then
		ips="$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | grep -v '^127\.' || true)"
	fi
	printf '%s\n' "$ips" | awk 'NF && !seen[$0]++'
}

hosts="127.0.0.1,localhost,::1"
while IFS= read -r ip; do
	[ -n "$ip" ] || continue
	hosts="${hosts},${ip}"
done < <(container_ips)
if command -v hostname >/dev/null 2>&1; then
	hn="$(hostname 2>/dev/null || true)"
	[ -n "$hn" ] && hosts="${hosts},${hn}"
fi
export OTP_LOCAL_ALLOWED_HOSTS="$hosts"
log "erlaubte Hosts: $hosts"

[ -f "$SERVER_PY" ] || {
	log "FEHLER: $SERVER_PY fehlt – Installation unvollstaendig (--update ausfuehren)."
	exit 1
}

# Der Server bindet 127.0.0.1 (Port aus der Unit) – hier nur starten.
# exec: systemd behaelt den Prozess als Main-Process (Restart=always greift).
cd "$(dirname "$SERVER_PY")" || exit 1
exec "$APP_DIR/venv/bin/python" "$SERVER_PY" --port "$BACKEND_PORT"
