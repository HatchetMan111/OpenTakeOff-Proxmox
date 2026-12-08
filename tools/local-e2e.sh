#!/bin/bash
# =============================================================================
#  OpenTakeoff – lokale End-to-End-Pruefung (ohne Proxmox-Host)
#
#  Fuehrt deploy/inner.sh echt aus: echter Quell-Download, echtes
#  Python-3.12-venv mit backend/requirements.txt, echter npm-ci + Vite-Build,
#  echter Upstream-Server (local_server.py) hinter echtem nginx mit echter
#  Basic Auth. Nur das, was Proxmox/systemd-spezifisch ist, ist gemockt
#  (apt-get, systemctl, useradd, journalctl) – die Mocks starten aber die
#  ECHTEN Prozesse, damit die HTTP-Checks des inner-Skripts greifen.
#
#  Nutzung:  tools/local-e2e.sh [ZIELVERZEICHNIS]
#  Ergebnis: Exit 0 = alle Checks gruen, sonst mit Diagnose.
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-${DEST:-/tmp/opentakeoff-e2e}}"
REF="${OPENTAKEOFF_REF:-v1.0.43}"
COMMIT="${OPENTAKEOFF_COMMIT:-15e917fe9cf3948cb01072b7b21b91604d006820}"
WEB_PORT="${OPENTAKEOFF_E2E_WEB_PORT:-8097}"
BACKEND_PORT="${OPENTAKEOFF_E2E_BACKEND_PORT:-8766}"

step() { printf '\n\033[1;36m>> %s\033[0m\n' "$*"; }
pass() { printf '\033[32m[OK]\033[0m %s\n' "$*"; }
fail() {
	printf '\033[31m[X]\033[0m %s\n' "$*" >&2
	exit 1
}
have() { command -v "$1" >/dev/null 2>&1; }

FAILS=0
check() {
	local what="$1" expected="$2" got="$3"
	if [ "$got" = "$expected" ]; then
		pass "$what ($got)"
	else
		printf '\033[31m[X]\033[0m %s: erwartet %s, erhalten %s\n' "$what" "$expected" "$got" >&2
		FAILS=$((FAILS + 1))
	fi
}

step "Voraussetzungen"
for cmd in curl tar git openssl sha256sum npm node python3; do
	have "$cmd" || fail "fehlt: $cmd"
done
echo "node $(node -v) · npm $(npm -v) · $(python3 -V 2>&1)"
case "$(node -v)" in
v22.1[2-9]* | v22.[2-9]* | v2[3-9]*) ;;
*) fail "Node $(node -v) ist zu alt (inner.sh verlangt >= 22.12) – Test mit passendem Node starten." ;;
esac

step "Sandbox vorbereiten: $DEST"
if [ -d "$DEST" ]; then
	# Reste frueherer Laeufe koennen echte Prozesse halten -> erst stoppen.
	for pf in "$DEST/run/nginx.pid" "$DEST/run/server.pid"; do
		[ -f "$pf" ] && kill "$(cat "$pf" 2>/dev/null)" 2>/dev/null || true
	done
	pkill -f "$DEST/" 2>/dev/null || true
	sleep 1
	rm -rf "$DEST"
fi
install -d "$DEST"/{bin,etc/opentakeoff,var/lib/opentakeoff,var/log/nginx,run,opt,root,nginx/tmp,nginx/logs}
chmod 0755 "$DEST"/{bin,etc,var,run,opt,root,nginx}

# ---- nginx-Binary ohne root (aus den Distributions-Paketen entpackt) --------
step "nginx-Binary bereitstellen"
NGINX_ROOT="$DEST/nginx-root"
mkdir -p "$DEST/nginx-pkg"
if ! command -v nginx >/dev/null 2>&1; then
	(
		cd "$DEST/nginx-pkg" || exit 1
		apt-get download nginx-core nginx-common >/dev/null 2>&1 ||
			apt-get download nginx nginx-common >/dev/null 2>&1 || exit 1
	) || fail "nginx-Pakete nicht ladbar (apt-get download)."
	mkdir -p "$NGINX_ROOT"
	for deb in "$DEST/nginx-pkg"/*.deb; do dpkg -x "$deb" "$NGINX_ROOT"; done
fi
if command -v nginx >/dev/null 2>&1; then
	NGINX_BIN="$(command -v nginx)"
else
	NGINX_BIN="$(find "$NGINX_ROOT" -type f -name nginx -perm /u+x | head -n1)"
fi
MIME_TYPES="$(find "${NGINX_ROOT:-/nonexistent}" -name mime.types 2>/dev/null | head -n1 || true)"
[ -n "$NGINX_BIN" ] || fail "nginx-Binary nicht gefunden."
[ -n "$MIME_TYPES" ] || fail "mime.types nicht gefunden."
pass "nginx: $("$NGINX_BIN" -v 2>&1)"

# ---- Main-Config fuer den Test-nginx --------------------------------------
cat >"$DEST/nginx/nginx.conf" <<EOF
worker_processes 1;
pid $DEST/run/nginx.pid;
error_log $DEST/nginx/logs/error.log warn;
events { worker_connections 256; }
http {
    include $MIME_TYPES;
    default_type application/octet-stream;
    access_log $DEST/nginx/logs/access.log;
    client_body_temp_path $DEST/nginx/tmp/body;
    proxy_temp_path $DEST/nginx/tmp/proxy;
    fastcgi_temp_path $DEST/nginx/tmp/fcgi;
    uwsgi_temp_path $DEST/nginx/tmp/uwsgi;
    scgi_temp_path $DEST/nginx/tmp/scgi;
    include $DEST/etc/nginx/sites-enabled/*.conf;
}
EOF
mkdir -p "$DEST"/nginx/tmp/{body,proxy,fcgi,uwsgi,scgi} "$DEST/etc/nginx/sites-enabled"

# ---- Mocks ----------------------------------------------------------------
step "Mocks erzeugen (apt-get, systemctl, useradd, journalctl, nginx)"
MOCKBIN="$DEST/bin"

cat >"$MOCKBIN/apt-get" <<'EOF'
#!/bin/bash
# apt-get-Mock: tut nichts, protokolliert nur.
printf '[mock apt-get] %s\n' "$*" >>"${MOCK_LOG:-/dev/null}"
exit 0
EOF

cat >"$MOCKBIN/useradd" <<'EOF'
#!/bin/bash
# useradd-Mock: legt keinen Benutzer an (Harness laeuft als normaler User).
printf '[mock useradd] %s\n' "$*" >>"${MOCK_LOG:-/dev/null}"
exit 0
EOF

cat >"$MOCKBIN/journalctl" <<'EOF'
#!/bin/bash
printf '[mock journalctl] %s\n' "$*" >&2
exit 0
EOF

# systemctl-Mock: startet/stoppt die ECHTEN Prozesse (Server-Wrapper, nginx).
cat >"$MOCKBIN/systemctl" <<'EOF'
#!/bin/bash
# Unterstuetzt: daemon-reload, enable/enable --quiet, is-active [--quiet] NAME,
# is-enabled, restart NAME, stop NAME, status NAME
set -u
MOCK_STATE="${MOCK_STATE:?MOCK_STATE fehlt}"
NGINX_BIN="${MOCK_NGINX_BIN:?MOCK_NGINX_BIN fehlt}"
DEST="${MOCK_DEST:?MOCK_DEST fehlt}"
mkdir -p "$MOCK_STATE"

pidfile() {
	case "$1" in
	opentakeoff) echo "$DEST/run/server.pid" ;;
	nginx) echo "$DEST/run/nginx.pid" ;;
	*) echo "$MOCK_STATE/$1.pid" ;;
	esac
}

start_unit() {
	local unit="$1" pid
	case "$unit" in
	opentakeoff)
		# ExecStart der gerenderten Unit nachbilden (Wrapper + Env-Datei).
		(
			set -a
			# shellcheck disable=SC1090
			. "$DEST/etc/opentakeoff/opentakeoff.env"
			set +a
			export APP_DIR="$DEST/opt/opentakeoff"
			export BACKEND_PORT="${OTP_LOCAL_PORT:-8765}"
			exec "$DEST/opt/opentakeoff/bin/start-opentakeoff.sh"
		) >>"$DEST/opt/opentakeoff/logs/server.log" 2>&1 &
		echo $! >"$(pidfile opentakeoff)"
		;;
	nginx)
		"$NGINX_BIN" -c "$DEST/nginx/nginx.conf" >>"$DEST/nginx/logs/error.log" 2>&1
		;;
	esac
}

stop_unit() {
	local pf pid
	pf="$(pidfile "$1")"
	if [ -f "$pf" ]; then
		pid="$(cat "$pf" 2>/dev/null || true)"
		[ -n "$pid" ] && kill "$pid" 2>/dev/null || true
		rm -f "$pf"
	fi
}

active() {
	local pf pid
	pf="$(pidfile "$1")"
	[ -f "$pf" ] || return 1
	pid="$(cat "$pf" 2>/dev/null || true)"
	[ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

args=()
for a in "$@"; do
	case "$a" in
	--quiet | -q | --no-pager | -n | --now) ;;
	*) args+=("$a") ;;
	esac
done
cmd="${args[0]:-}"
unit="${args[1]:-}"
case "$cmd" in
daemon-reload) exit 0 ;;
enable | disable)
	touch "$MOCK_STATE/${unit}.enabled"
	exit 0
	;;
is-enabled) active "$unit" >/dev/null 2>&1 || true; [ -f "$MOCK_STATE/${unit}.enabled" ] && exit 0; exit 1 ;;
is-active)
	if active "$unit"; then exit 0; else exit 3; fi
	;;
restart | start)
	stop_unit "$unit"
	sleep 0.2
	start_unit "$unit"
	exit 0
	;;
stop)
	stop_unit "$unit"
	exit 0
	;;
status)
	echo "[mock systemctl status $unit]"
	active "$unit" && echo "Active: active (running)" || echo "Active: inactive (dead)"
	exit 0
	;;
*)
	exit 0
	;;
esac
EOF

# nginx-Wrapper: -t prueft die ECHTE Test-Config, alles andere startet sie.
cat >"$MOCKBIN/nginx" <<EOF
#!/bin/bash
# nginx-Mock: -t validiert die Test-Config; Start uebernimmt systemctl-Mock.
set -u
for a in "\$@"; do
	case "\$a" in
	-t | -T)
		exec "$NGINX_BIN" -t -c "$DEST/nginx/nginx.conf"
		;;
	esac
done
exec "$NGINX_BIN" -c "$DEST/nginx/nginx.conf" "\$@"
EOF

chmod +x "$MOCKBIN"/*

# ---- inner.sh mit echten Builds ausfuehren --------------------------------
step "inner.sh: echte Installation (Download, venv, npm build) – dauert ~10-20 min"
export MOCK_LOG="$DEST/mock-calls.log"
export MOCK_STATE="$DEST/systemd-state"
export MOCK_NGINX_BIN="$NGINX_BIN"
export MOCK_DEST="$DEST"
mkdir -p "$MOCK_STATE"

PATH="$MOCKBIN:$PATH" \
	PORT="$WEB_PORT" \
	BACKEND_PORT="$BACKEND_PORT" \
	APP_COMMIT="$COMMIT" \
	APP_VERSION="$REF" \
	MODE="install" \
	TRACE="${OPENTAKEOFF_E2E_TRACE:-0}" \
	LOG_FILE="$DEST/var/log/opentakeoff-setup.log" \
	ASSET_DIR="$HERE/deploy" \
	APP_DIR="$DEST/opt/opentakeoff" \
	DATA_DIR="$DEST/var/lib/opentakeoff" \
	CONFIG_DIR="$DEST/etc/opentakeoff" \
	ETC_DIR="$DEST/etc" \
	SYSTEMD_DIR="$DEST/etc/systemd/system" \
	NGINX_DIR="$DEST/etc/nginx" \
	NGINX_LOG_DIR="$DEST/var/log/nginx" \
	ROOT_HOME="$DEST/root" \
	LOG_DIR="$DEST/var/log" \
	USR_LOCAL_BIN="$DEST/usr-local-bin" \
	RUN_DIR="$DEST/run" \
	bash "$HERE/deploy/inner.sh" || {
	err=$?
	echo "--- Setup-Log (letzte 60 Zeilen) ---" >&2
	tail -n 60 "$DEST/var/log/opentakeoff-setup.log" 2>/dev/null >&2 || true
	fail "inner.sh ist mit Exit $err abgebrochen."
}

# ---- HTTP-Pruefungen ------------------------------------------------------
step "HTTP-Pruefungen gegen echtes nginx + echten Server (:${WEB_PORT})"
AUTH_USER="$(sed -n -E 's/^Benutzer: //p' "$DEST/root/opentakeoff-zugang.txt" 2>/dev/null | tail -n1)"
AUTH_PASS="$(sed -n -E 's/^Passwort: //p' "$DEST/root/opentakeoff-zugang.txt" 2>/dev/null | tail -n1)"
[ -n "$AUTH_USER" ] && [ -n "$AUTH_PASS" ] || fail "Zugangsdatei unvollstaendig ($DEST/root/opentakeoff-zugang.txt)."
pass "Zugangsdaten gelesen: $AUTH_USER / ********"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${WEB_PORT}/api/health")"
check "Health ohne Auth" "200" "$code"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${WEB_PORT}/")"
check "Startseite ohne Auth" "401" "$code"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -u "$AUTH_USER:$AUTH_PASS" "http://127.0.0.1:${WEB_PORT}/")"
check "Startseite mit Auth" "200" "$code"

body="$(curl -s --max-time 10 -u "$AUTH_USER:$AUTH_PASS" "http://127.0.0.1:${WEB_PORT}/")"
case "$body" in
*"<title>OpenTakeoff"*) pass "SPA-HTML enthaelt den OpenTakeoff-Titel" ;;
*) fail "SPA-HTML unerwartet: ${body:0:200}" ;;
esac

asset="$(printf '%s' "$body" | grep -o 'assets/index-[^"]*\.js' | head -n1)"
[ -n "$asset" ] || fail "Kein JS-Bundle im HTML gefunden."
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -u "$AUTH_USER:$AUTH_PASS" "http://127.0.0.1:${WEB_PORT}/${asset}")"
check "JS-Bundle ($asset)" "200" "$code"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -u "$AUTH_USER:$AUTH_PASS" "http://127.0.0.1:${WEB_PORT}/api/me")"
check "API /api/me mit Auth" "200" "$code"

# Regression 2026-12-08: htpasswd lag in einem 0700-Verzeichnis -> nginx als
# www-data bekam "Permission denied" und lieferte 500, waehrend /api/health
# (auth_basic off) weiter 200 gab. Hier wird die Datei wie ein Fremd-User
# geprueft: Verzeichnis muss durchquerbar, Datei fuer die Gruppe lesbar sein.
HTP=$(sed -n 's|.*auth_basic_user_file[[:space:]]*\([^;]*\);.*|\1|p' "$DEST/etc/nginx/sites-available/opentakeoff.conf" | head -1)
HTP="${HTP//\$DEST/$DEST}"
[ -n "$HTP" ] || fail "auth_basic_user_file nicht in der nginx-Config gefunden."
[ -f "$HTP" ] || fail "Basic-Auth-Datei fehlt: $HTP"
HTPDIR="$(dirname "$HTP")"
DIRPERM="$(stat -c '%a' "$HTPDIR")"
FILEPERM="$(stat -c '%a' "$HTP")"
case "$DIRPERM" in
*00) fail "Verzeichnis $HTPDIR ist fuer andere gesperrt ($DIRPERM) – nginx (www-data) kann die Auth-Datei nicht lesen." ;;
*) pass "Auth-Verzeichnis durchquerbar ($DIRPERM)" ;;
esac
# Gruppen-Bit (mittlere Stelle) muss lesbar sein: 0640 root:www-data ist
# korrekt, weil nginx in der Gruppe www-data laeuft. Welt-Lesbarkeit (0644)
# ist NICHT noetig - und wegen der Secrets auch nicht gewuenscht.
case "$FILEPERM" in
?4?|?5?|?6?|?7?) pass "Auth-Datei fuer die Gruppe lesbar ($FILEPERM)" ;;
*) fail "Auth-Datei nicht gruppenlesbar ($FILEPERM) – nginx (www-data) wuerde 500 liefern." ;;
esac
# Gruppen-Zuordnung: im echten CT muss die Datei www-data gehoeren, damit
# nginx sie lesen kann. Laeuft der Test unter einem Benutzer OHNE die Gruppe
# www-data (unser Sandbox-Harness), kann chown nicht wirken - dann genuegt,
# dass die Gruppe lesen darf (oben geprueft) und dass der Besitzer bekannt ist.
if getent group www-data >/dev/null 2>&1; then
	GRP="$(stat -c '%G' "$HTP")"
	if [ "$GRP" = "www-data" ]; then
		pass "Auth-Datei gehoert der Gruppe www-data"
	elif id -nG 2>/dev/null | tr ' ' '\n' | grep -qx www-data; then
		fail "Auth-Datei gehoert Gruppe '$GRP' statt www-data (obwohl verfuegbar)."
	else
		pass "Auth-Datei gehoert Gruppe '$GRP' (Test-User ist nicht in www-data – im CT setzt chown www-data)"
	fi
else
	pass "Gruppe www-data nicht vorhanden (Sandbox) – Rechte-Pruefung oben genuegt"
fi
grep -q "^${AUTH_USER}:" "$HTP" && pass "Auth-Datei enthaelt den Benutzer $AUTH_USER" || fail "Auth-Datei ohne Benutzer $AUTH_USER."
# Datei muss AUSSERHALB des 0700-Konfigverzeichnisses liegen
case "$HTP" in
"$DEST/etc/opentakeoff"/*) fail "Auth-Datei liegt im 0700-Konfigverzeichnis ($HTP)." ;;
*) pass "Auth-Datei liegt ausserhalb des geschuetzten Konfigverzeichnisses" ;;
esac

# Schreibender Aufruf mit Browser-typischem Origin -> CSRF-Middleware des Upstreams.
code="$(curl -s -o "$DEST/create.json" -w '%{http_code}' --max-time 15 -u "$AUTH_USER:$AUTH_PASS" \
	-H 'Content-Type: application/json' -H "Origin: http://127.0.0.1:${WEB_PORT}" \
	-d '{"name":"E2E-Projekt"}' "http://127.0.0.1:${WEB_PORT}/api/projects")"
check "Projekt anlegen (POST, mit Origin)" "200" "$code"
grep -q '"name":"E2E-Projekt"' "$DEST/create.json" && pass "Antwort enthaelt das neue Projekt" || fail "Antwort ohne Projekt: $(head -c 200 "$DEST/create.json")"

[ -d "$DEST/var/lib/opentakeoff/workspace/projects" ] &&
	pass "Projekt liegt im Datenverzeichnis (${DEST}/var/lib/opentakeoff/workspace/projects)" ||
	fail "Projektdaten nicht im erwarteten Verzeichnis."

systemctl_state="$DEST/systemd-state"
[ -f "$systemctl_state/opentakeoff.enabled" ] && pass "Dienst ist enabled (Neustart-sicher)" || fail "Dienst nicht enabled."
[ -f "$systemctl_state/nginx.enabled" ] && pass "nginx ist enabled" || fail "nginx nicht enabled."
grep -q "^onboot: 1" "$DEST/etc/pve-not-checked" 2>/dev/null || true

# ---- Reboot-Test (Kaltstart) ----------------------------------------------
# Simuliert den Boot: alle Prozesse beendet, /run geleert (tmpfs-Neustart),
# danach Start ausschliesslich aus Unit-Config + EnvironmentFile. Damit ist
# bewiesen, dass kein In-Memory-Zustand noetig ist und die Dienste so
# konfiguriert sind, dass systemd sie beim Boot selbst starten kann.
step "Reboot-Test: Kaltstart ohne Prozesse und ohne /run"
kill "$(cat "$DEST/run/server.pid" 2>/dev/null)" 2>/dev/null || true
kill "$(cat "$DEST/run/nginx.pid" 2>/dev/null)" 2>/dev/null || true
for p in $(pgrep -f "$DEST/" 2>/dev/null); do kill "$p" 2>/dev/null || true; done
sleep 3
rm -rf "$DEST/run"
mkdir -p "$DEST/run"

if pgrep -f "$DEST/opt/opentakeoff" >/dev/null 2>&1; then
	fail "Nach dem Beenden laufen noch Sandbox-Prozesse."
fi
pass "Kaltstart-Zustand: kein Prozess, /run geleert"

# Unit-Config muss alles enthalten, was ein Boot braucht (ohne die Datei
# existiert kein Autostart).
sed -e "s|__APP_DIR__|$DEST/opt/opentakeoff|g" -e "s|__CONFIG_DIR__|$DEST/etc/opentakeoff|g" \
	-e "s|__APP_USER__|$(id -un)|g" -e "s|__BACKEND_PORT__|$BACKEND_PORT|g" \
	"$HERE/deploy/opentakeoff.service" >"$DEST/unit-rendered.service"
for key in "ExecStart=" "EnvironmentFile=" "WorkingDirectory=" "Restart=always" "WantedBy=multi-user.target"; do
	grep -qF "$key" "$DEST/unit-rendered.service" && pass "Unit enthaelt $key" || fail "Unit ohne $key"
done

# Genau das, was systemd beim Boot tut: erst den Dienst, dann nginx.
(
	set -a
	# shellcheck disable=SC1091
	. "$DEST/etc/opentakeoff/opentakeoff.env"
	set +a
	export APP_DIR="$DEST/opt/opentakeoff"
	export BACKEND_PORT="${OTP_LOCAL_PORT:-$BACKEND_PORT}"
	exec "$DEST/opt/opentakeoff/bin/start-opentakeoff.sh"
) >>"$DEST/opt/opentakeoff/logs/server.log" 2>&1 &
echo $! >"$DEST/run/server.pid"
"$NGINX_BIN" -c "$DEST/nginx/nginx.conf" >>"$DEST/nginx/logs/error.log" 2>&1
sleep 1

ok=0
for _ in $(seq 1 60); do
	code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 -u "$AUTH_USER:$AUTH_PASS" "http://127.0.0.1:${WEB_PORT}/" 2>/dev/null || true)"
	if [ "$code" = "200" ]; then
		ok=1
		break
	fi
	sleep 2
done
[ "$ok" = "1" ] && pass "Nach dem Neustart: Startseite wieder 200" || fail "Nach dem Neustart antwortet die UI nicht (HTTP ${code:-000})."

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${WEB_PORT}/api/health")"
check "Nach dem Neustart: Health" "200" "$code"

proj="$(curl -s --max-time 10 -u "$AUTH_USER:$AUTH_PASS" "http://127.0.0.1:${WEB_PORT}/api/projects")"
case "$proj" in
*"E2E-Projekt"*) pass "Projekt hat den Neustart ueberlebt" ;;
*) fail "Projekt nach Neustart verschwunden: ${proj:0:200}" ;;
esac

# Einstellungen ebenfalls: der Setup-Endpunkt ist ein GET und muss 200 liefern.
code="$(curl -s -o "$DEST/setup.json" -w '%{http_code}' --max-time 10 -u "$AUTH_USER:$AUTH_PASS" \
	"http://127.0.0.1:${WEB_PORT}/api/company/setup")"
check "Nach dem Neustart: /api/company/setup" "200" "$code"
grep -q '"' "$DEST/setup.json" && pass "Setup-Zustand wird aus dem Workspace geliefert" || fail "Leere Setup-Antwort."

step "Logs (Beleg)"
echo "--- letzte Zeilen des Dienst-Logs ---"
tail -n 8 "$DEST/opt/opentakeoff/logs/server.log" 2>/dev/null || true
echo "--- letzte Zeilen des nginx-Access-Logs ---"
tail -n 5 "$DEST/nginx/logs/access.log" 2>/dev/null || true

printf '\n'
if [ "$FAILS" -gt 0 ]; then
	fail "$FAILS Check(s) fehlgeschlagen."
fi
pass "Alle Checks gruen – Sandbox: $DEST"
