#!/bin/bash
# =============================================================================
#  OpenTakeoff – In-Container-Setup (inner.sh)
#
#  Laeuft als root IM LXC. Der Host-Installer (install/opentakeoff.sh) laedt
#  diese Datei samt Assets aus dem GitHub-Repo, schiebt sie per pct push nach
#  $ASSET_DIR und fuehrt sie per pct exec aus. Idempotent: jeder Schritt prueft
#  seinen Zustand, ein zweiter Lauf (--update) baut nur neu, was sich aendert.
#
#  Von aussen gesetzt:
#    PORT              Web-Port von nginx (0.0.0.0)                   8080
#    BACKEND_PORT      Port des Upstream-Servers auf 127.0.0.1        8765
#    APP_COMMIT        gepinnter Upstream-Commit                      Pflicht
#    APP_VERSION       Anzeige-Version (Tag)                          optional
#    MODE              install | update                               install
#    TRACE             1 = bash -x nach $ROOT_HOME/...-trace.log      0
#    LOG_FILE          Setup-Log (Host schreibt per tee hinein)
#  Optional: APP_DIR DATA_DIR APP_USER ASSET_DIR MEMORY_MB WEBUI_USER
#  Systempfade sind fuer das Mock-Harness ueberschreibbar (ETC_DIR, SYSTEMD_DIR,
#  NGINX_DIR, NGINX_LOG_DIR, ROOT_HOME, LOG_DIR, USR_LOCAL_BIN, RUN_DIR).
#
#  Ergebnis im Container:
#    $APP_DIR/source/backend      Upstream-Code (Commit $APP_COMMIT)
#    $APP_DIR/source/backend/static  gebautes React/Vite-Frontend
#    $APP_DIR/venv                Python 3.12 (uv) + backend/requirements.txt
#    $APP_DIR/bin/start-...sh     Start-Wrapper (Allowlist aus LAN-IPs)
#    $CONFIG_DIR/opentakeoff.env  Secrets/Ports (0640)
#    nginx :$PORT                 Basic Auth + Proxy -> 127.0.0.1:$BACKEND_PORT
#    opentakeoff.service          Restart=always, enabled
# =============================================================================

set -Eeuo pipefail

# ----------------------------------------------------------------- Parameter
PORT="${PORT:-8080}"
BACKEND_PORT="${BACKEND_PORT:-8765}"
MODE="${MODE:-install}"
TRACE="${TRACE:-0}"
APP_COMMIT="${APP_COMMIT:?APP_COMMIT fehlt (Upstream-Commit aus dem Host-Installer)}"
APP_VERSION="${APP_VERSION:-}"
APP_DIR="${APP_DIR:-/opt/opentakeoff}"
DATA_DIR="${DATA_DIR:-/var/lib/opentakeoff}"
CONFIG_DIR="${CONFIG_DIR:-/etc/opentakeoff}"
APP_USER="${APP_USER:-opentakeoff}"
ASSET_DIR="${ASSET_DIR:-/root/opentakeoff-assets}"
LOG_FILE="${LOG_FILE:-/var/log/opentakeoff-setup.log}"
WEBUI_USER="${WEBUI_USER:-admin}"

# Systempfade (nur das Mock-Harness ueberschreibt sie).
ETC_DIR="${ETC_DIR:-/etc}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
NGINX_DIR="${NGINX_DIR:-/etc/nginx}"
NGINX_LOG_DIR="${NGINX_LOG_DIR:-/var/log/nginx}"
ROOT_HOME="${ROOT_HOME:-/root}"
LOG_DIR="${LOG_DIR:-/var/log}"
USR_LOCAL_BIN="${USR_LOCAL_BIN:-/usr/local/bin}"
RUN_DIR="${RUN_DIR:-/run/opentakeoff}"

SRC="$APP_DIR/source"
BE="$SRC/backend"
FE="$SRC/frontend"
VENV="$APP_DIR/venv"
BIN_DIR="$APP_DIR/bin"
ENV_FILE="$CONFIG_DIR/opentakeoff.env"
# Basic-Auth-Datei NICHT in $CONFIG_DIR (das ist 0700 root:root, damit die
# Secrets geschuetzt sind). nginx laeuft als www-data und bekommt beim Lesen
# "Permission denied" -> HTTP 500 (Live-Fund 2026-12-08, /api/health ging
# weiter, weil dort auth_basic off steht). Deshalb liegt sie in $NGINX_DIR.
HTPASSWD="${HTPASSWD:-$NGINX_DIR/opentakeoff.htpasswd}"
CREDS_FILE="$ROOT_HOME/opentakeoff-zugang.txt"
NGINX_TEST_LOG="$LOG_DIR/opentakeoff-nginx-test.log"
SERVICE="opentakeoff"
UV_BIN="$USR_LOCAL_BIN/uv"

APT_LOG="$LOG_DIR/opentakeoff-apt.log"
PIP_LOG="$LOG_DIR/opentakeoff-pip.log"
NPM_LOG="$LOG_DIR/opentakeoff-npm.log"
BUILD_LOG="$LOG_DIR/opentakeoff-build.log"
GIT_LOG="$LOG_DIR/opentakeoff-git.log"
SVC_LOG="$APP_DIR/logs/server.log"

LOCAL_TOKEN=""
WEBUI_PASSWORD=""

ASSETS_REQUIRED=(
	inner.sh
	nginx-opentakeoff.conf
	opentakeoff.service
	start-opentakeoff.sh
)

# PATH nur ERGAENZEN (nie ueberschreiben) – /usr/local/bin fehlt im pct-exec-PATH.
for _p in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
	case ":${PATH:-}:" in
	*":$_p:") ;;
	*) export PATH="${PATH:-}${PATH:+:}$_p" ;;
	esac
done
export DEBIAN_FRONTEND=noninteractive
export LANG=C.UTF-8 LC_ALL=C.UTF-8
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-$APP_DIR/python}"
export UV_CACHE_DIR="${UV_CACHE_DIR:-$APP_DIR/.uv-cache}"
export npm_config_cache="${npm_config_cache:-$APP_DIR/.npm-cache}"

# ----------------------------------------------------------------- Ausgabe
c_info() { printf '[i] %s\n' "$*"; }
c_ok() { printf '\033[32m[OK]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
c_err() { printf '\033[31m[X]\033[0m %s\n' "$*" >&2; }
die() { c_err "$*"; exit 1; }

print_diagnosis() {
	c_err "--- systemctl status $SERVICE ---"
	timeout 20 systemctl status "$SERVICE" --no-pager -n 20 >&2 2>/dev/null || c_err "(nicht verfuegbar)"
	c_err "--- journalctl -u $SERVICE (letzte 40 Zeilen) ---"
	timeout 20 journalctl -u "$SERVICE" -n 40 --no-pager >&2 2>/dev/null || c_err "(nicht verfuegbar)"
	c_err "--- nginx error.log (letzte 20 Zeilen) ---"
	tail -n 20 "$NGINX_LOG_DIR/opentakeoff.error.log" >&2 2>/dev/null || c_err "(nicht verfuegbar)"
	if [ -s "$SVC_LOG" ]; then
		c_err "--- $SVC_LOG (letzte 20 Zeilen) ---"
		tail -n 20 "$SVC_LOG" >&2 2>/dev/null || true
	fi
}

on_error() {
	local code=$? line=$1 frame i=0
	trap - ERR
	c_err ""
	c_err "In-Container-Setup abgebrochen: Exit $code in Zeile $line."
	c_err "Befehl:  ${BASH_COMMAND}"
	while frame="$(caller "$i" 2>/dev/null)"; do
		c_err "Aufrufer: $frame"
		i=$((i + 1))
	done
	for frame in "$APT_LOG" "$PIP_LOG" "$NPM_LOG" "$BUILD_LOG" "$GIT_LOG"; do
		if [ -s "$frame" ]; then
			c_err "--- $(basename "$frame") (letzte 20 Zeilen) ---"
			tail -n 20 "$frame" >&2 2>/dev/null || true
		fi
	done
	print_diagnosis
	c_err ""
	c_err "Naechste Schritte:"
	c_err "  1) Installer auf dem Host erneut ausfuehren (idempotent), optional mit Trace:"
	c_err "     OPENTAKEOFF_TRACE=1 bash -c \"\$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTakeOff-Proxmox/main/install/opentakeoff.sh)\""
	c_err "  2) Logs: $LOG_FILE, $APT_LOG, $PIP_LOG, $NPM_LOG, $BUILD_LOG, $GIT_LOG"
	exit "$code"
}
trap 'on_error $? $LINENO' ERR

# ----------------------------------------------------------------- Helfer
chown_app() {
	if id "$APP_USER" >/dev/null 2>&1; then
		chown -R "$APP_USER:$APP_USER" "$@" 2>/dev/null || true
	fi
}

as_app_user() {
	if id "$APP_USER" >/dev/null 2>&1 && [ "$(id -u)" = "0" ]; then
		runuser -u "$APP_USER" -- env HOME="$APP_DIR" "$@"
	else
		env HOME="$APP_DIR" "$@"
	fi
}

render() {
	# render QUELLE ZIEL – Platzhalter ersetzen (Pfade enthalten kein |).
	sed -e "s|__WEB_PORT__|$PORT|g" \
		-e "s|__PORT__|$PORT|g" \
		-e "s|__BACKEND_PORT__|$BACKEND_PORT|g" \
		-e "s|__APP_DIR__|$APP_DIR|g" \
		-e "s|__DATA_DIR__|$DATA_DIR|g" \
		-e "s|__CONFIG_DIR__|$CONFIG_DIR|g" \
		-e "s|__APP_USER__|$APP_USER|g" \
		-e "s|__LOG_DIR__|$NGINX_LOG_DIR|g" \
		-e "s|__NGINX_LOG_DIR__|$NGINX_LOG_DIR|g" \
		-e "s|__HTPASSWD_FILE__|$HTPASSWD|g" \
		-e "s|__LOCAL_TOKEN__|$LOCAL_TOKEN|g" \
		"$1" >"$2"
}

ensure_env_key() {
	# ensure_env_key SCHLUESSEL WERT – nur eintragen, wenn der Schluessel fehlt.
	if ! grep -q -E "^[[:space:]]*$1=" "$ENV_FILE" 2>/dev/null; then
		printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"
	fi
}

get_env_key() {
	sed -n -E "s/^[[:space:]]*$1=//p" "$ENV_FILE" 2>/dev/null | tail -n1
}

apt_update() {
	local rc=0
	c_info "apt: update ..."
	if ! timeout 600 apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=30 \
		-o Acquire::https::Timeout=30 -o DPkg::Lock::Timeout=120 update >>"$APT_LOG" 2>&1; then
		rc=$?
		c_err "apt-get update fehlgeschlagen (Exit $rc) – relevante Zeilen aus $APT_LOG:"
		grep -nE '^(E:|Err:|W:)|Failed|Unable|Could not|Temporary failure' "$APT_LOG" | tail -n 20 >&2 || true
		tail -n 10 "$APT_LOG" >&2 || true
	fi
	return "$rc"
}

apt_install() {
	local tag="$1" rc=0
	shift
	c_info "apt: installiere $tag ..."
	if ! timeout 1200 apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=30 \
		-o Acquire::https::Timeout=30 -o DPkg::Lock::Timeout=120 \
		install -y -qq --no-install-recommends "$@" >>"$APT_LOG" 2>&1; then
		rc=$?
		c_err "apt-get install ($tag) fehlgeschlagen (Exit $rc) – relevante Zeilen aus $APT_LOG:"
		grep -nE '^(E:|Err:|W:)|Depends:|not going to be installed|Unable to|Failed to fetch|has no installation candidate' "$APT_LOG" |
			tail -n 25 >&2 || true
		tail -n 10 "$APT_LOG" >&2 || true
		return "$rc"
	fi
	c_ok "$tag installiert."
	return 0
}

# ----------------------------------------------------------------- Schritte
step_trace() {
	install -d -m 0755 "$LOG_DIR" "$(dirname "$LOG_FILE")"
	for log in "$APT_LOG" "$PIP_LOG" "$NPM_LOG" "$BUILD_LOG" "$GIT_LOG"; do
		: >"$log" 2>/dev/null || true
	done
	if [ "$TRACE" = "1" ]; then
		install -d -m 0700 "$ROOT_HOME"
		exec {TRACE_FD}>>"$ROOT_HOME/opentakeoff-trace.log"
		BASH_XTRACEFD="$TRACE_FD"
		PS4='+ (${BASH_SOURCE##*/}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'
		set -x
	fi
}

step_apt() {
	# Grube (bekannt): der apt-Sandbox-Benutzer _apt darf resolv.conf nicht
	# lesen (getent ok, apt tot) -> Datei lesbar machen, sonst Sandbox aus.
	chmod 0644 "$ETC_DIR/resolv.conf" 2>/dev/null || true
	if id _apt >/dev/null 2>&1 && ! runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
		c_warn "apt-Sandbox-Benutzer _apt loest keine Namen auf -> APT::Sandbox::User=root"
		install -d -m 0755 "$ETC_DIR/apt/apt.conf.d"
		printf 'APT::Sandbox::User "root";\n' >"$ETC_DIR/apt/apt.conf.d/99opentakeoff-sandbox"
	fi
	apt_update || exit 1
	# Kernpakete: nginx (Frontdoor), git (Checkout), build-essential (einige
	# Python-Pakete bauen C-Extensions), PDF-Bibliotheken fuer WeasyPrint.
	apt_install "Basispakete (curl, git, nginx, Build-Tools, PDF-Bibliotheken)" \
		curl ca-certificates openssl git nginx tar xz-utils unzip \
		build-essential python3 \
		libpango-1.0-0 libpangoft2-1.0-0 libharfbuzz0b libfontconfig1 libcairo2 \
		libgdk-pixbuf-2.0-0 libffi-dev shared-mime-info fonts-dejavu-core \
		libgl1 libglib2.0-0 libsm6 libxext6 libxrender1 || exit 1
}

step_user_dirs() {
	install -d -m 0755 "$APP_DIR" "$BIN_DIR" "$APP_DIR/logs" "$APP_DIR/.npm-cache"
	install -d -m 0700 "$CONFIG_DIR"
	install -d -m 0750 "$DATA_DIR"
	install -d -m 0755 "$RUN_DIR"
	if ! id "$APP_USER" >/dev/null 2>&1; then
		useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin --user-group "$APP_USER"
		c_ok "Dienst-Benutzer $APP_USER angelegt."
	fi
	chown_app "$DATA_DIR"
	chown_app "$APP_DIR/logs"
	c_ok "Verzeichnisse: $APP_DIR, $DATA_DIR, $CONFIG_DIR"
}

step_assets() {
	local f
	for f in "${ASSETS_REQUIRED[@]}"; do
		[ -s "$ASSET_DIR/$f" ] || die "Asset unvollstaendig: $ASSET_DIR/$f (Download abgebrochen – Installer erneut starten)."
	done
	install -m 0755 "$ASSET_DIR/start-opentakeoff.sh" "$BIN_DIR/start-opentakeoff.sh"
	c_ok "Installer-Assets uebernommen."
}

step_uv() {
	# Debian 13 hat nur Python 3.13; der Upstream braucht zwingend 3.12
	# (rapidocr-onnxruntime 1.4.4 hat keinen 3.13-Build, requirements.txt
	# bricht auf 3.13+ absichtlich ab). uv bringt CPython 3.12 mit – ohne
	# Fremd-Repository, per geprueftem Release-Tarball.
	if [ -x "$UV_BIN" ] && "$UV_BIN" --version >/dev/null 2>&1; then
		c_ok "uv vorhanden: $("$UV_BIN" --version 2>/dev/null)"
		return 0
	fi
	local arch ver url tmp sha_expected sha_actual
	case "$(uname -m)" in
	x86_64 | amd64) arch="x86_64" ;;
	aarch64 | arm64) arch="aarch64" ;;
	*) die "Nicht unterstuetzte Architektur fuer uv: $(uname -m)" ;;
	esac
	ver="0.13.13"
	url="https://github.com/astral-sh/uv/releases/download/${ver}/uv-${arch}-unknown-linux-gnu.tar.gz"
	tmp="$(mktemp -d)"
	c_info "uv: lade $ver ($arch) ..."
	curl -fsSL --connect-timeout 20 --max-time 300 --retry 3 "$url" -o "$tmp/uv.tar.gz" ||
		die "uv-Download fehlgeschlagen: $url"
	sha_expected="$(curl -fsSL --connect-timeout 20 --max-time 60 "${url}.sha256" 2>/dev/null | awk '{print $1}' || true)"
	if [ -n "$sha_expected" ]; then
		sha_actual="$(sha256sum "$tmp/uv.tar.gz" | awk '{print $1}')"
		[ "$sha_expected" = "$sha_actual" ] ||
			die "uv-Pruefsumme falsch (erwartet $sha_expected, erhalten $sha_actual) – Download korrupt."
		c_ok "uv-Pruefsumme stimmt (${sha_expected:0:12})."
	else
		c_warn "Keine uv-Pruefsumme vom Server ladbar – fahre ohne Hash-Pruefung fort."
	fi
	tar -xzf "$tmp/uv.tar.gz" -C "$tmp" || die "uv-Archiv nicht entpackbar."
	install -d -m 0755 "$(dirname "$UV_BIN")"
	install -m 0755 "$tmp/uv-${arch}-unknown-linux-gnu/uv" "$UV_BIN"
	rm -rf "$tmp"
	"$UV_BIN" --version >/dev/null 2>&1 || die "uv laesst sich nicht ausfuehren ($UV_BIN)."
	c_ok "uv installiert: $("$UV_BIN" --version)"
}

step_source() {
	# Quellbaum per GitHub-Tarball des gepinnten Commits (codeload). Ein
	# git-Clone waere groesser und empfindlicher (Partial/Shallow-Reste nach
	# abgebrochenem Lauf); der Tarball ist immer ein sauberer Stand.
	# Upstreams Checkout enthaelt 80 MB Test-Fixtures (backend/tests, e2e),
	# die fuer den Betrieb nicht gebraucht werden -> nach dem Entpacken raus.
	local ref="${APP_COMMIT}" url tmp
	url="https://codeload.github.com/Kentucky-ai/opentakeoff/tar.gz/${ref}"
	tmp="$(mktemp -d)"
	if [ "$MODE" = "update" ] && [ -f "$SRC/.opentakeoff-commit" ] && [ "$(cat "$SRC/.opentakeoff-commit")" = "$ref" ]; then
		c_ok "Quellcode bereits auf ${ref:0:12} – ueberspringe Download."
		rm -rf "$tmp"
		return 0
	fi
	c_info "lade Quellcode ${ref:0:12} (~80 MB) ..."
	if ! curl -fsSL --connect-timeout 20 --max-time 900 --retry 3 "$url" -o "$tmp/src.tar.gz" >>"$GIT_LOG" 2>&1; then
		c_err "Download fehlgeschlagen: $url"
		tail -n 20 "$GIT_LOG" >&2 2>/dev/null || true
		die "Quellcode-Download fehlgeschlagen – Commit '${ref}' existiert? (Log: $GIT_LOG)"
	fi
	[ -s "$tmp/src.tar.gz" ] || die "Quellcode-Archiv ist leer ($url)."
	install -d -m 0755 "$SRC"
	if ! tar -xzf "$tmp/src.tar.gz" -C "$tmp" >>"$GIT_LOG" 2>&1; then
		c_err "Archiv nicht entpackbar – Ausgabe:"
		tail -n 20 "$GIT_LOG" >&2 2>/dev/null || true
		die "Quellcode-Archiv beschaedigt (Log: $GIT_LOG)."
	fi
	local extracted
	extracted="$(find "$tmp" -maxdepth 1 -mindepth 1 -type d -name 'opentakeoff-*' | head -n1)"
	[ -n "$extracted" ] && [ -f "$extracted/backend/local_server.py" ] ||
		die "Quellcode-Archiv hat eine unerwartete Struktur (kein backend/local_server.py)."
	# Atomarer Tausch: alte Version bleibt bis zum erfolgreichen mv als .old liegen.
	rm -rf "$SRC.old"
	if [ -d "$SRC" ]; then mv "$SRC" "$SRC.old"; fi
	mv "$extracted" "$SRC" || { mv "$SRC.old" "$SRC" 2>/dev/null || true; die "Quellbaum konnte nicht ersetzt werden."; }
	rm -rf "$SRC.old" "$tmp"
	rm -rf "$SRC/backend/tests" "$SRC/backend/__pycache__" "$SRC/e2e" "$SRC/evals" "$SRC/docs" "$SRC/desktop" 2>/dev/null || true
	printf '%s\n' "$ref" >"$SRC/.opentakeoff-commit"
	c_ok "Quellcode bereit (${ref:0:12})."
}

step_python() {
	local pyver=""
	if [ -x "$VENV/bin/python" ]; then
		pyver="$("$VENV/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || echo "")"
	fi
	if [ "$pyver" = "3.12" ]; then
		c_info "venv: Python 3.12 vorhanden – aktualisiere Abhaengigkeiten ..."
	else
		c_info "venv: erstelle Python 3.12 (uv) ..."
		rm -rf "$VENV" 2>/dev/null || true
		UV_PYTHON_INSTALL_DIR="$UV_PYTHON_INSTALL_DIR" timeout 900 "$UV_BIN" venv --python 3.12 --seed "$VENV" >>"$PIP_LOG" 2>&1 ||
			die "uv venv (Python 3.12) fehlgeschlagen – Log: $PIP_LOG"
	fi
	[ -x "$VENV/bin/python" ] || die "venv unvollstaendig: $VENV/bin/python fehlt."
	[ -f "$BE/requirements-reading.txt" ] || die "requirements-reading.txt fehlt im Checkout (Upstream-Struktur geaendert?)."
	c_info "pip: installiere backend/requirements.txt (dauert einige Minuten) ..."
	# Netzwerk-Timeout bei grossen Wheels (psycopg-binary, numpy, onnxruntime):
	# uv bricht bei 30 s Download-Timeout ab. Live-Fund 2026-12-08. Deshalb
	# hoeheres Timeout + ein Retry mit frischem Cache.
	local attempt rc=1
	for attempt in 1 2; do
		if UV_PYTHON_INSTALL_DIR="$UV_PYTHON_INSTALL_DIR" UV_CACHE_DIR="$UV_CACHE_DIR" \
			UV_HTTP_TIMEOUT=300 \
			timeout 3600 "$UV_BIN" pip install --python "$VENV/bin/python" \
			-r "$BE/requirements.txt" >>"$PIP_LOG" 2>&1; then
			rc=0
			break
		fi
		rc=$?
		c_warn "pip-Durchlauf ${attempt} fehlgeschlagen (Exit ${rc})."
		if grep -q "network timeout\|Network timeout\|Failed to download" "$PIP_LOG" 2>/dev/null; then
			c_warn "Netzwerk-Timeout erkannt – Cache leeren und erneut versuchen ..."
			rm -rf "$UV_CACHE_DIR" 2>/dev/null || true
			sleep 5
		else
			break
		fi
	done
	if [ "$rc" != "0" ]; then
		c_err "pip install fehlgeschlagen (Exit ${rc}) – letzte 20 Zeilen:"
		tail -n 20 "$PIP_LOG" >&2 2>/dev/null || true
		die "pip install fehlgeschlagen – Log: $PIP_LOG"
	fi
	as_app_user "$VENV/bin/python" -c 'import sys, fastapi, uvicorn, weasyprint, rapidocr_onnxruntime; print("python", "%d.%d" % sys.version_info[:2])' ||
		die "Python-Umgebung unbrauchbar (Import-Test fehlgeschlagen) – Log: $PIP_LOG"
	c_ok "Python-Umgebung bereit ($("$VENV/bin/python" -V 2>&1))."
}

step_node() {
	# Vite 8 braucht ^20.19 || >=22.12; der Upstream startet den
	# Geometry-Engine-CLI mit --experimental-strip-types (stabil ab Node
	# 22.12) – Debian-13-Node 20.19 kann das NICHT. Deshalb Node 22.
	if command -v node >/dev/null 2>&1 &&
		node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit((a>22||(a===22&&b>=12))?0:1)' 2>/dev/null; then
		c_ok "Node $(node -v) genuegt (>= v22.12)."
		return 0
	fi
	c_info "node: installiere offizielles Node-22-Release ..."
	local arch ver base tmp sha_expected sha_actual
	case "$(uname -m)" in
	x86_64 | amd64) arch="x64" ;;
	aarch64 | arm64) arch="arm64" ;;
	*) die "Nicht unterstuetzte Architektur fuer Node: $(uname -m)" ;;
	esac
	ver="22.23.5"
	base="https://nodejs.org/dist/v${ver}"
	tmp="$(mktemp -d)"
	curl -fsSL --connect-timeout 20 --max-time 600 --retry 3 \
		"${base}/node-v${ver}-linux-${arch}.tar.xz" -o "$tmp/node.tar.xz" ||
		die "Node-Download fehlgeschlagen (${base}/node-v${ver}-linux-${arch}.tar.xz)"
	sha_expected="$(curl -fsSL --connect-timeout 20 --max-time 60 "${base}/SHASUMS256.txt" 2>/dev/null |
		awk -v f="node-v${ver}-linux-${arch}.tar.xz" '$2 == f {print $1}' || true)"
	sha_actual="$(sha256sum "$tmp/node.tar.xz" | awk '{print $1}')"
	if [ -n "$sha_expected" ]; then
		[ "$sha_expected" = "$sha_actual" ] ||
			die "Node-Pruefsumme falsch (erwartet $sha_expected, erhalten $sha_actual)."
		c_ok "Node-Pruefsumme stimmt (${sha_expected:0:12})."
	else
		c_warn "Keine Node-Pruefsumme ladbar – fahre ohne Hash-Pruefung fort."
	fi
	rm -rf "$APP_DIR/node"
	install -d -m 0755 "$APP_DIR/node"
	tar -xJf "$tmp/node.tar.xz" -C "$APP_DIR/node" --strip-components=1 || die "Node-Archiv nicht entpackbar."
	rm -rf "$tmp"
	local link
	for link in node npm npx; do
		ln -sf "$APP_DIR/node/bin/$link" "$USR_LOCAL_BIN/$link"
	done
	hash -r 2>/dev/null || true
	command -v node >/dev/null 2>&1 || die "node nach Installation nicht im PATH ($USR_LOCAL_BIN/node)."
	c_ok "Node $(node -v), npm $(npm -v) installiert ($APP_DIR/node)."
}

step_frontend() {
	local stamp="$APP_DIR/.frontend-build"
	local head
	head="$(cat "$SRC/.opentakeoff-commit" 2>/dev/null || echo "$APP_COMMIT")"
	if [ "$MODE" = "update" ] && [ -f "$BE/static/index.html" ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$head" ]; then
		c_ok "Frontend bereits fuer ${head:0:12} gebaut – ueberspringe Build."
		return 0
	fi
	step_node
	c_info "frontend: npm ci + vite build (dauert einige Minuten) ..."
	(
		cd "$FE" || exit 1
		if [ -f package-lock.json ]; then
			timeout 1800 npm ci --no-audit --no-fund >>"$NPM_LOG" 2>&1
		else
			timeout 1800 npm install --no-audit --no-fund >>"$NPM_LOG" 2>&1
		fi
	) || die "npm ci fehlgeschlagen – Log: $NPM_LOG"
	(
		cd "$FE" || exit 1
		timeout 1800 npm run build >>"$BUILD_LOG" 2>&1
	) || die "vite build fehlgeschlagen – Log: $BUILD_LOG"
	[ -f "$BE/static/index.html" ] || die "Build unvollstaendig: $BE/static/index.html fehlt (Log: $BUILD_LOG)"
	# nginx laeuft als www-data und muss die Assets lesen koennen.
	chmod -R a+rX "$BE/static" 2>/dev/null || true
	# Der Dienst laeuft als $APP_USER und schreibt in den Quellbaum
	# (pricing.cache.json, __pycache__). Ohne Ownership scheitert der Start.
	if id "$APP_USER" >/dev/null 2>&1; then
		chown -R "$APP_USER:$APP_USER" "$SRC" "$VENV" 2>/dev/null || true
	fi
	printf '%s\n' "$head" >"$stamp"
	# Caches sind wieder herunterladbar und kosten ~1 GB – nach dem Build weg.
	rm -rf "$UV_CACHE_DIR" "$npm_config_cache" "$APP_DIR/node_modules" 2>/dev/null || true
	c_ok "Frontend gebaut ($(du -sh "$BE/static" 2>/dev/null | cut -f1) in backend/static)."
}

step_env() {
	install -d -m 0700 "$CONFIG_DIR"
	if [ ! -s "$ENV_FILE" ]; then
		# -o/-g nur als root (Harness laeuft als normaler Benutzer).
		if [ "$(id -u)" = "0" ]; then
			install -m 0640 -o root -g root /dev/null "$ENV_FILE"
		else
			install -m 0640 /dev/null "$ENV_FILE"
		fi
		c_info "Konfiguration: erzeuge Secrets ..."
	fi
	chmod 0640 "$ENV_FILE" 2>/dev/null || true
	# Secrets bleiben ueber --update erhalten: sonst waeren angemeldete
	# Browser (Local-Token-Cookie) ausgesperrt und Projekt-Links ungueltig.
	ensure_env_key OTP_LOCAL "1"
	ensure_env_key SPLINE_WORKSPACE "$DATA_DIR/workspace"
	# Werte mit Leerzeichen MUESSEN gequotet sein: systemd EnvironmentFile
	# und `set -a; . datei` lesen die Zeile sonst als "Befehl nicht gefunden"
	# (Live-Fund im E2E: "Schaetzer: Befehl nicht gefunden").
	ensure_env_key OTP_LOCAL_USER_NAME '"Lokaler Schaetzer"'
	ensure_env_key OTP_LOCAL_USER_EMAIL '"lokal@opentakeoff.lan"'
	ensure_env_key OTP_LOCAL_PORT "$BACKEND_PORT"
	ensure_env_key SPLINE_SESSION_SECRET "$(openssl rand -hex 32)"
	ensure_env_key OTP_SECRET_KEY "$(openssl rand -hex 24)"
	ensure_env_key OTP_LOCAL_TOKEN "$(openssl rand -hex 32)"
	LOCAL_TOKEN="$(get_env_key OTP_LOCAL_TOKEN)"
	[ -n "$LOCAL_TOKEN" ] || die "OTP_LOCAL_TOKEN konnte nicht erzeugt werden ($ENV_FILE)."
	chmod 0640 "$ENV_FILE"
	install -d -m 0750 "$DATA_DIR/workspace"
	chown_app "$DATA_DIR"
	c_ok "Konfiguration bereit: $ENV_FILE (Secrets bleiben bei --update erhalten)."
}

step_nginx() {
	local conf="$NGINX_DIR/sites-available/opentakeoff.conf"
	install -d -m 0755 "$NGINX_DIR/sites-available" "$NGINX_DIR/sites-enabled" "$NGINX_LOG_DIR"
	# Basic-Auth: neues Passwort NUR anlegen, wenn noch keins existiert.
	if [ ! -s "$HTPASSWD" ]; then
		WEBUI_PASSWORD="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)"
		[ -n "$WEBUI_PASSWORD" ] || die "Passwort-Erzeugung fehlgeschlagen (openssl)."
		printf '%s:%s\n' "$WEBUI_USER" "$(openssl passwd -apr1 "$WEBUI_PASSWORD")" >"$HTPASSWD"
		c_ok "Basic-Auth angelegt (Benutzer $WEBUI_USER)."
	else
		# Passwort steht im Klartext nur in der Zugangsdatei (0600 root), damit
		# die Summary es bei jedem Lauf zeigen kann.
		WEBUI_PASSWORD="$(sed -n -E 's/^Passwort: //p' "$CREDS_FILE" 2>/dev/null | tail -n1 || true)"
		c_ok "Basic-Auth vorhanden (Benutzer unveraendert)."
	fi
	chmod 0640 "$HTPASSWD"
	if [ "$(id -u)" = "0" ]; then
		# nginx (www-data) muss die Datei lesen koennen; das Verzeichnis
		# (/etc/nginx) ist 0755, also kein 0700-Problem wie in $CONFIG_DIR.
		chown root:www-data "$HTPASSWD" 2>/dev/null || chown root:root "$HTPASSWD" 2>/dev/null || true
	fi
	# Lese-Selbsttest: wenn die Datei fuer "other" gesperrt und die Gruppe
	# falsch ist, liefert nginx spaeter 500 - hier sofort pruefen und laut werden.
	if [ -n "${WEBUI_PASSWORD:-}" ]; then
		if ! grep -q "^${WEBUI_USER}:" "$HTPASSWD" 2>/dev/null; then
			die "Basic-Auth-Datei ${HTPASSWD} ist nicht lesbar oder leer – nginx wuerde HTTP 500 liefern."
		fi
	fi

	# Zugangsdatei neu schreiben (Passwort nur, wenn bekannt).
	{
		printf 'OpenTakeoff – Weboberflaeche\n'
		printf 'Benutzer: %s\n' "$WEBUI_USER"
		if [ -n "$WEBUI_PASSWORD" ]; then
			printf 'Passwort: %s\n' "$WEBUI_PASSWORD"
		fi
		printf 'URL:      http://<CONTAINER-IP>:%s\n' "$PORT"
	} >"$CREDS_FILE"
	chmod 0600 "$CREDS_FILE"

	render "$ASSET_DIR/nginx-opentakeoff.conf" "$conf"
	# Enthaelt den Local-Token -> nur root und die nginx-Gruppe lesen.
	chmod 0640 "$conf"
	if [ "$(id -u)" = "0" ]; then
		chown root:www-data "$conf" 2>/dev/null || true
	fi
	ln -sf "$conf" "$NGINX_DIR/sites-enabled/opentakeoff.conf"
	rm -f "$NGINX_DIR/sites-enabled/default"
	if ! nginx -t >"$NGINX_TEST_LOG" 2>&1; then
		c_err "nginx -t schlug fehl – volle Ausgabe:"
		cat "$NGINX_TEST_LOG" >&2 || true
		c_err "--- gerenderte Konfiguration ($conf) ---"
		grep -vE '__LOCAL_TOKEN__|auth_basic_user_file' "$conf" >&2 || true
		die "nginx-Konfiguration ungueltig ($conf)."
	fi
	c_ok "nginx-Konfiguration aktiv (:${PORT} -> 127.0.0.1:${BACKEND_PORT})"
}

step_service() {
	install -d -m 0755 "$SYSTEMD_DIR"
	render "$ASSET_DIR/$SERVICE.service" "$SYSTEMD_DIR/$SERVICE.service"
	chmod 0644 "$SYSTEMD_DIR/$SERVICE.service"
	systemctl daemon-reload
	systemctl enable "$SERVICE" >/dev/null 2>&1 || die "systemctl enable $SERVICE fehlgeschlagen."
	systemctl enable nginx >/dev/null 2>&1 || c_warn "systemctl enable nginx fehlgeschlagen."
	c_ok "systemd: $SERVICE und nginx sind enabled (starten beim Boot)."
}

step_start() {
	c_info "starte $SERVICE ..."
	systemctl restart "$SERVICE" || die "systemctl restart $SERVICE fehlgeschlagen."
	local i
	for i in $(seq 1 90); do
		if curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:${BACKEND_PORT}/api/health" 2>/dev/null; then
			break
		fi
		if ! systemctl is-active --quiet "$SERVICE"; then
			c_err "Dienst ist waehrend des Starts gestorben."
			print_diagnosis
			die "Dienst $SERVICE laeuft nicht."
		fi
		sleep 1
	done
	c_info "starte nginx (neu) ..."
	systemctl restart nginx || die "systemctl restart nginx fehlgeschlagen (nginx -t + $NGINX_LOG_DIR/opentakeoff.error.log pruefen)."
	c_ok "Dienste gestartet."
}

step_verify() {
	local code health i
	c_info "verifiziere Weboberflaeche ..."
	code=""
	for i in $(seq 1 60); do
		code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORT}/api/health" 2>/dev/null || true)"
		[ "$code" = "200" ] && break
		sleep 1
	done
	if [ "$code" != "200" ]; then
		c_err "Health-Check ueber nginx antwortet mit HTTP ${code:-000} (erwartet 200)."
		c_err "--- direkter Backend-Check ---"
		curl -s -o /dev/null -w 'backend: HTTP %{http_code}\n' --max-time 5 "http://127.0.0.1:${BACKEND_PORT}/api/health" >&2 2>/dev/null || true
		print_diagnosis
		die "Weboberflaeche antwortet nicht."
	fi
	health="$(curl -s --max-time 5 "http://127.0.0.1:${PORT}/api/health" 2>/dev/null || true)"
	c_ok "Health-Check: HTTP 200 (Version: $(printf '%s' "$health" | grep -o '"version":"[^"]*"' | head -1 | cut -d'"' -f4 || true))"
	# Ohne Anmeldung muss 401 kommen (Schutz aktiv).
	code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${PORT}/" 2>/dev/null || true)"
	if [ "$code" = "401" ]; then
		c_ok "Basic-Auth aktiv (ohne Anmeldung: HTTP 401)."
	else
		c_warn "Ohne Anmeldung antwortet die Startseite mit HTTP $code (erwartet 401)."
	fi
	# Mit Anmeldung muss die SPA kommen. Das ist ein HARTES Kriterium: ein 500
	# hier heisst, dass die Basic-Auth-Datei fuer www-data nicht lesbar ist
	# (Live-Fund 2026-12-08, /api/health ging weiter wegen auth_basic off).
	code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -u "${WEBUI_USER}:${WEBUI_PASSWORD}" "http://127.0.0.1:${PORT}/" 2>/dev/null || true)"
	if [ "$code" = "200" ]; then
		c_ok "Anmeldung funktioniert (HTTP 200 auf /)."
	else
		c_err "Anmeldung lieferte HTTP ${code:-000} (erwartet 200)."
		c_err "--- nginx error.log (letzte 10 Zeilen) ---"
		tail -n 10 "$NGINX_LOG_DIR/opentakeoff.error.log" >&2 2>/dev/null || true
		c_err "--- Rechte der Basic-Auth-Datei ---"
		ls -l "$HTPASSWD" >&2 2>/dev/null || c_err "(Datei fehlt: $HTPASSWD)"
		c_err "--- Rechte des Verzeichnisses ---"
		ls -ld "$(dirname "$HTPASSWD")" >&2 2>/dev/null || true
		print_diagnosis
		die "Weboberflaeche liefert ${code:-000} statt 200 – Basic-Auth/.htaccess-Rechte pruefen."
	fi
	systemctl is-active --quiet "$SERVICE" || die "Dienst $SERVICE ist nach der Verifikation nicht aktiv."
	systemctl is-active --quiet nginx || die "nginx ist nach der Verifikation nicht aktiv."
	c_ok "Dienste aktiv: $SERVICE, nginx."
}

# ----------------------------------------------------------------- Ablauf
main() {
	c_info "OpenTakeoff – In-Container-Setup (Modus: $MODE)"
	step_trace
	step_apt
	step_user_dirs
	step_assets
	step_uv
	step_source
	step_python
	step_env
	step_frontend
	step_nginx
	step_service
	step_start
	step_verify
	c_ok ""
	c_ok "Setup abgeschlossen (Version $APP_VERSION, Modus $MODE)."
}
main "$@"
