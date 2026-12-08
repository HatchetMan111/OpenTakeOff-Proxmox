#!/bin/bash
# =============================================================================
#  OpenTakeoff – Mock-Harness fuer install/opentakeoff.sh
#
#  Fuehrt den Host-Installer in einem User-Namespace (EUID 0, ohne echtes root)
#  mit gefaelschten Proxmox-/Netzwerk-Befehlen aus. Kein echter Container und
#  keine Downloads: geprueft werden Ablauf, Argumente, Storage-/Template-Wahl,
#  Fehlerpfade und Ausgaben.
#
#  Der schwere In-Container-Teil (apt, venv, Build) ist hier gemockt – dafuer
#  gibt es tools/local-e2e.sh, das den echten inner.sh ausfuehrt.
#
#  Nutzung:  bash test/run-harness.sh        (KEEP=1 behaelt das Arbeitsverzeichnis)
# =============================================================================
set -Eeuo pipefail

# Der Installer verlangt root (Proxmox-Host). Im User-Namespace wird der User
# auf root abgebildet – so laeuft der Harness ohne echtes sudo.
if [ "$(id -u)" -ne 0 ]; then
	exec unshare -rm bash "$0" "$@"
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
INSTALLER="$REPO/install/opentakeoff.sh"
WORK="$(mktemp -d)"
MOCKBIN="$WORK/bin"
CALLS="$WORK/calls.log"
STATE="$WORK/state"
FIX="$WORK/fixtures"
OUT="$WORK/output.log"
: >"$CALLS"
mkdir -p "$MOCKBIN" "$STATE" "$FIX"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
cleanup() {
	if [ "${KEEP:-0}" = "1" ]; then echo "WORK=$WORK"; return; fi
	rm -rf "$WORK"
}
trap cleanup EXIT

ASSERT() {
	# ASSERT "Beschreibung" "Muster" [Datei]  – Muster als fixed string
	local what="$1" needle="$2" file="${3:-}"
	if [ -n "$file" ]; then
		if grep -qF -- "$needle" "$file" 2>/dev/null; then ok "$what"; else bad "$what (nicht in $file: '$needle')"; fi
	else
		if grep -qF -- "$needle" "$OUT" 2>/dev/null; then ok "$what"; else bad "$what (nicht in der Ausgabe: '$needle')"; fi
	fi
}
ASSERT_NOT() {
	local what="$1" needle="$2" file="${3:-}"
	if [ -n "$file" ]; then
		if grep -qF -- "$needle" "$file" 2>/dev/null; then bad "$what (unerwartet in $file: '$needle')"; else ok "$what"; fi
	else
		if grep -qF -- "$needle" "$OUT" 2>/dev/null; then bad "$what (unerwartet in der Ausgabe: '$needle')"; else ok "$what"; fi
	fi
}
CALLED() {
	# CALLED "Beschreibung" "substring"
	local what="$1" needle="$2"
	if grep -qF -- "$needle" "$CALLS" 2>/dev/null; then ok "$what"; else bad "$what (kein pct-Aufruf '$needle')"; fi
}

# ----------------------------------------------------------------- Fixtures
# Echte Asset-Dateien aus deploy/ (der Installer pusht sie unveraendert).
for f in inner.sh nginx-opentakeoff.conf opentakeoff.service start-opentakeoff.sh; do
	cp "$REPO/deploy/$f" "$FIX/$f"
done
# Das In-Container-Setup wird im Harness nicht ausgefuehrt -> winziger Stub.
printf '#!/bin/bash\necho "[fixture inner] MODE=${MODE:-}"\n' >"$FIX/inner.sh"

cat >"$STATE/pctlist" <<'EOF'
VMID Status Name
100 running other-container
101 stopped gardener
EOF

# PVE 9.1 (ProxSmartHome): zusaetzliche %-Spalte am Ende.
cat >"$STATE/pvesm" <<'EOF'
Name             Type     Status           Total            Used       Available        %
local            dir      active        100.00 GiB       40.00 GiB       60.00 GiB    40.00
local-lvm      lvmthin    active        157.00 GiB       12.00 GiB      145.00 GiB     7.64
backup           dir      active       1000.00 GiB      900.00 GiB      100.00 GiB    90.00
EOF

cat >"$STATE/pveam-avail" <<'EOF'
debian-13-standard_13.1-2_amd64.tar.zst   123.93MB
debian-13-standard_13.1-2_arm64.tar.zst   118.00MB
debian-12-standard_12.7-1_amd64.tar.zst   120.11MB
EOF

: >"$STATE/pveam-local"
: >"$STATE/created"
: >"$STATE/started"
: >"$STATE/destroyed"

# ----------------------------------------------------------------- Mocks
cat >"$MOCKBIN/pct" <<'MOCK'
#!/bin/bash
echo "pct $*" >>"$MOCK_CALLS"
state="${MOCK_STATE:?}"
exists() { [ "$1" = "100" ] || [ "$1" = "101" ] || grep -qx "$1" "$state/created" 2>/dev/null || grep -qx "$1" "$state/destroyed" 2>/dev/null; }
running() { grep -qx "$1" "$state/started" 2>/dev/null; }
case "$1" in
list) cat "$state/pctlist" ;;
status)
	id="$2"
	exists "$id" || { echo "CT $id does not exist" >&2; exit 1; }
	if running "$id"; then echo "status: running"; else echo "status: stopped"; fi
	;;
config)
	id="$2"
	exists "$id" || { echo "CT $id does not exist" >&2; exit 1; }
	# Fremde Container (in pveconf-Fixture) haben einen anderen Hostnamen.
	if [ -f "$state/pveconf-$id" ]; then
		cat "$state/pveconf-$id"
	else
		awk -v i="$id" '$1 == i {print "hostname: " $NF}' "$state/pctlist" 2>/dev/null || true
	fi
	echo "memory: ${MOCK_MEMORY:-4096}"
	echo "onboot: 1"
	echo "net0: name=eth0,bridge=vmbr0,ip=dhcp,firewall=0"
	;;
create)
	# Felder: <id> <template> --option wert ...
	echo "Creating CT $2 ..."
	if [ "${FAIL_SPAWN:-0}" = "1" ]; then
		echo "sync_wait: Failed to spawn" >&2
		exit 0     # Live-Grube: pct create meldet trotzdem Exit 0
	fi
	if [ "${FAIL_AFTER_CREATE:-0}" = "1" ]; then
		echo "$2" >>"$state/created"
		echo "$2" >>"$state/started"
		printf 'hostname: %s\n' "${MOCK_CT_NAME:-opentakeoff}" >"$state/pveconf-$2"
		echo "volume activation failed" >&2
		exit 1
	fi
	if [ "${FAIL_CREATE_PARTIAL:-0}" = "1" ]; then
		# Live-Fall ProxSmartHome: pct create bricht ab, die CT-Config bleibt.
		echo "$2" >>"$state/created"
		echo "lvm name 'vztmpl/x.tar.zst' contains illegal characters" >&2
		exit 1
	fi
	echo "$2" >>"$state/created"
	echo "$2" >>"$state/started"
	echo "$2" >"$state/last-args"
	printf '%s\n' "$*" >"$state/last-create"
	;;
start)
	if [ "${FAIL_SPAWN:-0}" = "1" ]; then
		echo "run_buffer: no such container" >&2
		exit 1
	fi
	echo "$2" >>"$state/started"
	;;
stop | destroy)
	grep -vx "$2" "$state/started" >"$state/s.tmp" 2>/dev/null || true
	mv "$state/s.tmp" "$state/started" 2>/dev/null || true
	if [ "$1" = "destroy" ]; then
		echo "$2" >>"$state/destroyed"
		echo "destroyed CT $2"
	fi
	;;
set) ;;
exec)
	# pct exec <id> -- ... : nur auf laufendem CT, sonst Exit 255 (Live-Grube)
	id="$2"
	running "$id" || { echo "CT $id is not running" >&2; exit 255; }
	shift 2
	[ "${1:-}" = "--" ] && shift
	case " $* " in
	*"hostname -I"*) echo "${MOCK_IP-10.0.0.55} " ;;
	*getent*) exit "${MOCK_DNS_RC:-0}" ;;
	*"cat "*) exit 0 ;;
	*systemctl*) echo "active" ;;
	*journalctl*) echo "journalctl $*" ;;
	*inner.sh*) echo "[fixture inner]" ;;
	*tail*) echo "[fixture log]" ;;
	*"sed -n"*) echo "s3cret-pw" ;;
	*) exit 0 ;;
	esac
	;;
push | pull)
	: ;;
reboot)
	running "$2" || { echo "CT $2 is not running" >&2; exit 1; }
	;;
*) exit 0 ;;
esac
MOCK

cat >"$MOCKBIN/qm" <<'MOCK'
#!/bin/bash
echo "qm $*" >>"$MOCK_CALLS"
[ "$1" = "list" ] && { echo "      VMID NAME"; echo "       900 somevm"; }
exit 0
MOCK

cat >"$MOCKBIN/pvesm" <<'MOCK'
#!/bin/bash
echo "pvesm $*" >>"$MOCK_CALLS"
state="${MOCK_STATE:?}"
if [ "$1" = "status" ]; then
	case " $* " in
	*" --content vztmpl "*) cat "$state/pvesm-vztmpl" ;;
	*) cat "$state/pvesm" ;;
	esac
fi
exit 0
MOCK

cat >"$MOCKBIN/pveam" <<'MOCK'
#!/bin/bash
echo "pveam $*" >>"$MOCK_CALLS"
state="${MOCK_STATE:?}"
case "$1" in
update) exit 0 ;;
available) cat "$state/pveam-avail" ;;
list) cat "$state/pveam-local" ;;
download)
	# pveam download <storage> <name> -> Template liegt danach im Cache
	echo "$3" >>"$state/pveam-local"
	;;
*) exit 0 ;;
esac
MOCK

cat >"$MOCKBIN/pveversion" <<'MOCK'
#!/bin/bash
echo "pve-manager/8.2.4/abcd1234 (running kernel: 6.8.4-2-pve)"
MOCK

cat >"$MOCKBIN/dpkg" <<'MOCK'
#!/bin/bash
if [ "$1" = "--print-architecture" ]; then echo "${MOCK_ARCH:-amd64}"; exit 0; fi
exec /usr/bin/dpkg "$@"
MOCK

# curl: keine Netzanfragen. GitHub-API -> keine SHA (Installer faellt auf BRANCH
# zurueck), Raw-Downloads -> Fixture-Datei, HTTP-Checks -> MOCK_HTTP_CODE.
cat >"$MOCKBIN/curl" <<'MOCK'
#!/bin/bash
echo "curl $*" >>"$MOCK_CALLS"
out=""
write_code=0
url=""
prev=""
for a in "$@"; do
	case "$a" in
	-o) prev="o" ;;
	-w) prev="w" ;;
	*)
		if [ "$prev" = "o" ]; then out="$a"; prev=""; fi
		case "$a" in
		http://* | https://*) url="$a" ;;
		esac
		if [ "$prev" = "w" ]; then
			case "$a" in *http_code*) write_code=1 ;; esac
			prev=""
		fi
		;;
	esac
done
case "$url" in
*api.github.com*)
	exit 22
	;;
*raw.githubusercontent.com*)
	name="${url##*/}"
	name="${name%%\?*}"
	src="${MOCK_STATE:?}/../fixtures/$name"
	if [ -s "$src" ]; then
		if [ -n "$out" ]; then cp "$src" "$out"; else cat "$src"; fi
		exit 0
	fi
	exit 22
	;;
*)
	code="${MOCK_HTTP_CODE:-200}"
	if [ "$write_code" = "1" ]; then printf '%s' "$code"; exit 0; fi
	printf '{"components":{"workspace":"ok"},"version":"1.0.43","ui":"built"}'
	exit 0
	;;
esac
MOCK

chmod +x "$MOCKBIN"/*

# Der Preflight prueft /etc/pve (Proxmox-Marker). Im User-Namespace gehoert /etc
# root und ist nicht beschreibbar -> Ausweichpfad, den der Installer akzeptiert.
PVE_MARKER="$WORK/etc-pve"
mkdir -p "$PVE_MARKER"

# ----------------------------------------------------------------- Runner
run_installer() {
	# run_installer [args...] – Ausgabe nach $OUT, Exit-Code in $RC (nie != 0 an
	# den Harness zurueckgeben: sonst killt set -e die ganze Gruppe).
	: >"$OUT"
	set +e
	PATH="$MOCKBIN:$PATH" \
		MOCK_CALLS="$CALLS" MOCK_STATE="$STATE" \
		OPENTAKEOFF_INTERFACES_FILE="$FIX/interfaces" \
		OPENTAKEOFF_PVE_DIR="$PVE_MARKER" \
		bash "$INSTALLER" "$@" >>"$OUT" 2>&1
	RC=$?
	set -e
	return 0
}

reset_state() {
	: >"$CALLS"
	: >"$OUT"
	: >"$STATE/created"; : >"$STATE/started"; : >"$STATE/destroyed"
	: >"$STATE/pveam-local"
	# Reste frueherer Abschnitte (pveconf-*, /etc/pve-Marker) wuerden sonst
	# spaetere Faelle falsch positiv machen (Hostname "opentakeoff" gefunden).
	rm -f "$STATE"/pveconf-* 2>/dev/null || true
	rm -rf "$PVE_MARKER"/lxc "$PVE_MARKER"/qemu-server 2>/dev/null || true
	cat >"$STATE/pvesm-vztmpl" <<'PVEAM'
Name             Type     Status           Total            Used       Available        %
local            dir      active        100.00 GiB       40.00 GiB       60.00 GiB    40.00
PVEAM
	printf 'auto vmbr0\niface vmbr0 inet static\n' >"$FIX/interfaces"
	cat >"$STATE/pctlist" <<'EOF'
VMID Status Name
100 running other-container
101 stopped gardener
EOF
}

# ----------------------------------------------------------------- Faelle
printf '\n\033[1m== Argument-Parsing und Hilfe ==\033[0m\n'
reset_state
run_installer --help
[ "$RC" = "0" ] && ok "--help endet mit 0" || bad "--help endet mit $RC"
ASSERT "--help nennt den Einzeiler" "bash -c \"\$(wget -qLO -"
ASSERT "--help nennt --update" "--update"
ASSERT "--help nennt --uninstall" "--uninstall"
ASSERT "--help zeigt den Web-Port" "8080"

reset_state
run_installer --unbekannt
[ "$RC" != "0" ] && ok "Unbekannte Option endet mit Fehler" || bad "Unbekannte Option wurde akzeptiert"
ASSERT "Unbekannte Option wird benannt" "Unbekannte Option: --unbekannt"

reset_state
run_installer --cores abc
[ "$RC" != "0" ] && ok "Ungueltige --cores werden abgelehnt" || bad "Ungueltige --cores akzeptiert"
ASSERT "Fehler nennt --cores" "--cores erwartet eine ganze Zahl"

reset_state
run_installer --memory 512
[ "$RC" != "0" ] && ok "Zu wenig RAM wird abgelehnt" || bad "512 MB RAM akzeptiert"
ASSERT "RAM-Minimum wird genannt" "mindestens 2048 MB"

reset_state
run_installer --disk 4
[ "$RC" != "0" ] && ok "Zu kleine Disk wird abgelehnt" || bad "4 GB Disk akzeptiert"

reset_state
run_installer --hostname "Gross_Buch"
[ "$RC" != "0" ] && ok "Ungueltiger Hostname wird abgelehnt" || bad "Ungueltiger Hostname akzeptiert"

printf '\n\033[1m== Einzeiler-Form (bash -c ... -- --update) ==\033[0m\n'
reset_state
# Genau die Aufrufform des Einzeilers: $0 = "--" (Grube aus frueheren Lives).
set +e
PATH="$MOCKBIN:$PATH" MOCK_CALLS="$CALLS" MOCK_STATE="$STATE" \
	bash -c "bash '$INSTALLER' -- --update" >>"$OUT" 2>&1
RC=$?
set -e
ASSERT_NOT "'--' wird nicht als unbekannte Option gemeldet" "Unbekannte Option: --"
reset_state
cat >"$STATE/pctlist" <<'PCTLIST'
VMID Status Name
100 running other-container
101 stopped opentakeoff
PCTLIST
run_installer --status
ASSERT "Status findet den Container per Namenssuche (gestoppt -> Start)" "101" "$OUT"

printf '\n\033[1m== Storage-Wahl ==\033[0m\n'
reset_state
run_installer
[ "$RC" = "0" ] && ok "Installation laeuft durch (Mock)" || bad "Installation endet mit $RC"
ASSERT "Thin-Pool wird bevorzugt (local-lvm, nicht Host-dir)" "Storage automatisch: local-lvm"
ASSERT "Container-ID ist die naechste freie" "Neuer Container: 102"
ASSERT "Hostname ist opentakeoff" "Hostname: opentakeoff"
CALLED "pct create mit lvmthin-Storage" "pct create 102 local:vztmpl/debian-13-standard"
CALLED "rootfs auf demselben Storage" "local-lvm:16"
CALLED "onboot=1 wird gesetzt" "--onboot 1"
CALLED "unprivileged" "--unprivileged 1"
CALLED "nesting fuer Docker-freie Builds" "--features nesting=1"
ASSERT "amd64-Template gewaehlt" "debian-13-standard_13.1-2_amd64.tar.zst"
ASSERT_NOT "kein arm64-Template" "_arm64.tar.zst"
ASSERT "Zusammenfassung zeigt die URL" "http://10.0.0.55:8080"
ASSERT "Summary zeigt Benutzer" "Benutzer : admin"
ASSERT "Summary zeigt Passwort" "Passwort : s3cret-pw"
ASSERT "Summary nennt Update" "--update"
ASSERT "onboot wird bestaetigt" "onboot=1"

printf '\n\033[1m== Explizite Optionen ==\033[0m\n'
reset_state
run_installer --id 300 --cores 6 --memory 8192 --disk 32 --storage local --web-port 9090 --hostname mein-takeoff
[ "$RC" = "0" ] && ok "Installation mit expliziten Optionen laeuft" || bad "Installation endet mit $RC"
CALLED "explizite ID 300" "pct create 300"
CALLED "explizite Kerne" "--cores 6"
CALLED "explizites RAM" "--memory 8192"
CALLED "expliziter rootfs-Storage" "--rootfs local:32"
ASSERT "eigener Hostname" "mein-takeoff"

reset_state
run_installer --storage gibt-es-nicht
[ "$RC" != "0" ] && ok "Unbekannter Storage wird abgelehnt" || bad "Unbekannter Storage akzeptiert"
ASSERT "Fehler nennt den Storage" "Storage 'gibt-es-nicht'"

printf '\n\033[1m== Vorhandener Container / --force ==\033[0m\n'
reset_state
cat >"$STATE/pctlist" <<'EOF'
VMID Status Name
100 running other-container
101 stopped opentakeoff
EOF
run_installer
[ "$RC" != "0" ] && ok "Zweite Installation ohne --force wird abgelehnt" || bad "Doppelte Installation akzeptiert"
ASSERT "Hinweis auf --update/--force" "Bitte '--update'"
: >"$CALLS"
run_installer --force --yes
[ "$RC" = "0" ] && ok "--force --yes ersetzt den Container" || bad "--force --yes endet mit $RC"
CALLED "alter Container wird geloescht" "pct destroy 101"
ASSERT "neue freie ID nach dem Loeschen" "Neuer Container: 102"

printf '\n\033[1m== Template-Handling ==\033[0m\n'
reset_state
# Template liegt schon im Cache -> kein Download
printf 'debian-13-standard_13.1-2_amd64.tar.zst\n' >"$STATE/pveam-local"
run_installer
ASSERT "Cache-Template wird gemeldet" "Template bereits im Cache"
ASSERT_NOT "kein Download bei Cache-Treffer" "Lade Template aus dem Katalog"

reset_state
rm -f "$STATE/pveam-local"; : >"$STATE/pveam-local"
run_installer
ASSERT "Template wird aus dem Katalog geladen" "Lade Template aus dem Katalog"
CALLED "pveam download auf den vztmpl-Storage" "pveam download local"

reset_state
MOCK_ARCH=arm64 run_installer
ASSERT "arm64-Host waehlt arm64-Template" "_arm64.tar.zst"

printf '\n\033[1m== Regressionen: Template-Storage != rootfs-Storage ==\033[0m\n'
# Live-Fund ProxSmartHome 2026-12-08 (PVE 9.1.1): pct create bekam
# "local-lvm:vztmpl/..." -> "lvm name ... contains illegal characters",
# weil der rootfs-Thin-Pool keine Templates halten kann.
reset_state
run_installer
[ "$RC" = "0" ] && ok "Installation laeuft mit getrenntem Template-Storage" || bad "Installation endet mit $RC"
CALLED "Template kommt vom vztmpl-Storage (local)" "pct create 102 local:vztmpl/"
ASSERT_NOT "kein Template-Pfad auf dem rootfs-Pool" "pct create 102 local-lvm:vztmpl"
CALLED "rootfs liegt auf dem Thin-Pool" "--rootfs local-lvm:16"
ASSERT "Freiplatz wird korrekt gelesen (PVE 9 %-Spalte)" "145.0 GB frei"
ASSERT_NOT "kein 0.0-GB-Artefakt" "0.0 GB frei"

# Template-Storage ist NICHT "local", sondern ein anderer dir-Storage.
reset_state
cat >"$STATE/pvesm-vztmpl" <<'VZTMPL'
Name             Type     Status           Total            Used       Available        %
templates        dir      active        200.00 GiB       10.00 GiB      190.00 GiB     5.00
VZTMPL
run_installer
[ "$RC" = "0" ] && ok "Installation laeuft mit eigenem Template-Storage" || bad "Installation endet mit $RC"
CALLED "Template vom einzigen vztmpl-Storage" "pct create 102 templates:vztmpl/"

# Gar kein Storage mit vztmpl-Content -> klare Diagnose statt kryptischem pct-Fehler.
reset_state
printf 'Name             Type     Status           Total            Used       Available        %%\n' >"$STATE/pvesm-vztmpl"
run_installer
[ "$RC" != "0" ] && ok "Fehlender vztmpl-Storage wird erkannt" || bad "Fehlender vztmpl-Storage als Erfolg gemeldet"
ASSERT "Diagnose nennt den fehlenden Content" "Content 'vztmpl'"

printf '\n\033[1m== Regressionen: fremde CTs / ID-Vergabe (Live 2026-12-08) ==\033[0m\n'
# --force --id auf einen FREMDEN Container darf ihn nicht loeschen.
reset_state
echo 101 >>"$STATE/created"; echo 101 >>"$STATE/started"
printf 'hostname: fremder-container\n' >"$STATE/pveconf-101"
run_installer --id 101 --force --yes
[ "$RC" != "0" ] && ok "--force auf fremden CT bricht ab" || bad "--force auf fremden CT lief durch"
ASSERT "Abbruch nennt den Fremd-Hostnamen" "fremder-container"
ASSERT_NOT "fremder CT wird bei --force NICHT geloescht" "pct destroy 101" "$CALLS"

# --uninstall --id auf einen fremden Container ebenfalls nicht.
reset_state
echo 101 >>"$STATE/created"; echo 101 >>"$STATE/started"
printf 'hostname: fremder-container\n' >"$STATE/pveconf-101"
run_installer --id 101 --uninstall --yes
[ "$RC" != "0" ] && ok "--uninstall auf fremden CT bricht ab" || bad "--uninstall auf fremden CT lief durch"
ASSERT_NOT "fremder CT wird bei --uninstall NICHT geloescht" "pct destroy 101" "$CALLS"

# --update --id auf einen fremden Container ebenfalls nicht.
reset_state
echo 101 >>"$STATE/created"; echo 101 >>"$STATE/started"
printf 'hostname: fremder-container\n' >"$STATE/pveconf-101"
run_installer --id 101 --update
[ "$RC" != "0" ] && ok "--update auf fremden CT bricht ab" || bad "--update auf fremden CT lief durch"
ASSERT "Update-Abbruch nennt den Grund" "falscher Container"

# Belegt, aber NICHT in pct list/qm list (nur als /etc/pve/lxc/106.conf vorhanden).
# Live: find_free_id meldete 106 als frei, pct create brach ab, der Aufraeum-Code
# loeschte anschliessend einen fremden Container.
reset_state
# Kein bestehender OpenTakeoff-Container (sonst bricht step_resolve vorher ab).
cat >"$STATE/pctlist" <<'PCL'
VMID Status Name
100 running other-container
PCL
mkdir -p "$PVE_MARKER/lxc" "$PVE_MARKER/qemu-server"
: >"$PVE_MARKER/lxc/101.conf"
: >"$PVE_MARKER/lxc/106.conf"
: >"$PVE_MARKER/qemu-server/107.conf"
run_installer
[ "$RC" = "0" ] && ok "Installation laeuft mit belegten Cluster-IDs" || bad "Installation endet mit $RC"
ASSERT "belegte Cluster-IDs (101/106/107) werden uebersprungen" "Neuer Container: 102"

# ID ist beim finalen Check belegt (Race: jemand anderes legt sie an) ->
# Abbruch VOR pct create und KEIN destroy.
reset_state
# create-Objekt existiert (ct_exists true), aber mit FREMDEM Hostnamen.
echo 102 >>"$STATE/created"
printf 'hostname: fremder-container\n' >"$STATE/pveconf-102"
cat >>"$STATE/pctlist" <<'RACE'
102 running fremder-container
RACE
run_installer --id 102
[ "$RC" != "0" ] && ok "belegte ID bricht ab" || bad "belegte ID als Erfolg gemeldet"
ASSERT "Abbruch nennt die belegte ID" "--force"
ASSERT_NOT "fremder Container wird NICHT geloescht" "pct destroy 102" "$CALLS"

printf '\n\033[1m== Fehlerpfade ==\033[0m\n'
reset_state
FAIL_CREATE_PARTIAL=1 run_installer
[ "$RC" != "0" ] && ok "pct-create-Abbruch wird erkannt" || bad "pct-create-Abbruch als Erfolg gemeldet"
# Der Mock legt bei FAIL_CREATE_PARTIAL keine Config an -> nichts zu loeschen.
ASSERT_NOT "Abbruch ohne fremden Container zu loeschen" "pct destroy 102" "$CALLS"

# Von DIESEM Lauf angelegt (richtiger Hostname) + Fehler -> aufraeumen ist ok.
reset_state
FAIL_AFTER_CREATE=1 run_installer
[ "$RC" != "0" ] && ok "Abbruch nach pct create wird erkannt" || bad "Abbruch nach create als Erfolg"
ASSERT "Aufraeumen wird angekuendigt" "von diesem Lauf angelegten Container"
CALLED "eigener Container wird entfernt" "pct destroy 102"

# FEHLERFALL aus dem Live-Lauf: Container existiert, gehoert aber NICHT uns.
# Der Aufraeum-Code darf ihn unter keinen Umstaenden loeschen.
reset_state
FAIL_AFTER_CREATE=1 MOCK_CT_NAME=fremder-container run_installer
[ "$RC" != "0" ] && ok "Abbruch wird erkannt (fremder CT)" || bad "Abbruch als Erfolg gemeldet"
ASSERT "fremder CT wird ausdruecklich geschont" "gehoert nicht zu diesem Lauf"
ASSERT_NOT "fremder CT wird NICHT geloescht" "pct destroy 102" "$CALLS"

reset_state
FAIL_SPAWN=1 run_installer
[ "$RC" != "0" ] && ok "Nicht startender Container wird erkannt" || bad "Gestoppter Container als Erfolg gemeldet"
ASSERT "Architektur-Diagnose wird gedruckt" "Template-Architektur"

reset_state
MOCK_DNS_RC=1 run_installer
ASSERT "DNS-Fallback wird versucht" "Fallback-Nameserver"

reset_state
MOCK_HTTP_CODE=502 run_installer
[ "$RC" != "0" ] && ok "Fehlender HTTP-200 wird erkannt" || bad "HTTP 502 als Erfolg gemeldet"
ASSERT "HTTP-Code wird in der Meldung genannt" "502"

printf '\n\033[1m== Update / Status / Logs ==\033[0m\n'
reset_state
cat >"$STATE/pctlist" <<'EOF'
VMID Status Name
100 running other-container
101 running opentakeoff
EOF
: >"$STATE/created"; echo 101 >"$STATE/created"; echo 101 >"$STATE/started"
printf 'hostname: opentakeoff\n' >"$STATE/pveconf-101"
run_installer --update
[ "$RC" = "0" ] && ok "--update laeuft durch" || bad "--update endet mit $RC"
ASSERT "Update meldet den Modus" "update"
ASSERT_NOT "Update legt keinen neuen Container an" "pct create"

reset_state
run_installer --status
[ "$RC" != "0" ] && ok "--status ohne Container meldet Fehler" || bad "--status ohne Container endet mit 0"

reset_state
cat >"$STATE/pctlist" <<'EOF'
VMID Status Name
100 running other-container
101 stopped opentakeoff
EOF
run_installer --status
[ "$RC" = "0" ] && ok "--status findet den gestoppten Container" || bad "--status endet mit $RC"
ASSERT "gestoppter Container wird gestartet" "ist gestoppt"
ASSERT "Status zeigt die Adresse" "http://10.0.0.55:8080"

reset_state
cat >"$STATE/pctlist" <<'EOF'
VMID Status Name
100 running other-container
101 running opentakeoff
EOF
run_installer --logs 42
[ "$RC" = "0" ] && ok "--logs laeuft" || bad "--logs endet mit $RC"
ASSERT "Log-Zeilen werden uebergeben" "-n 42"

reset_state
run_installer --uninstall
[ "$RC" != "0" ] && ok "--uninstall ohne --yes bricht ohne Terminal ab" || bad "--uninstall ohne --yes lief durch"

reset_state
cat >"$STATE/pctlist" <<'EOF'
VMID Status Name
100 running other-container
101 running opentakeoff
EOF
: >"$STATE/started"; echo 101 >"$STATE/started"
printf 'hostname: opentakeoff\n' >"$STATE/pveconf-101"
run_installer --uninstall --yes
[ "$RC" = "0" ] && ok "--uninstall --yes loescht" || bad "--uninstall --yes endet mit $RC"
CALLED "Container wird zerstoert" "pct destroy 101"

printf '\n\033[1m== Bash-Syntax / ShellCheck ==\033[0m\n'
if bash -n "$INSTALLER" 2>/dev/null; then ok "install/opentakeoff.sh: bash -n"; else bad "install/opentakeoff.sh: Syntaxfehler"; fi
if bash -n "$REPO/deploy/inner.sh" 2>/dev/null; then ok "deploy/inner.sh: bash -n"; else bad "deploy/inner.sh: Syntaxfehler"; fi
if command -v shellcheck >/dev/null 2>&1; then
	if shellcheck -S warning "$INSTALLER" "$REPO/deploy/inner.sh" "$REPO/deploy/start-opentakeoff.sh" 2>/dev/null; then
		ok "ShellCheck (warning) sauber"
	else
		bad "ShellCheck meldet Warnungen"
	fi
else
	printf '  \033[33mSKIP\033[0m shellcheck nicht installiert\n'
fi

printf '\n'
if [ "$FAIL" -gt 0 ]; then
	printf '\033[31m%s Pass, %s Fail\033[0m\n' "$PASS" "$FAIL"
	exit 1
fi
printf '\033[32mAlle %s Checks gruen.\033[0m\n' "$PASS"
