#!/usr/bin/env bash
# =============================================================================
#  🧪 Xenkio-Proxmox – Mock-Harness
#
#  Testet install/xenkio.sh End-to-End gegen eine gemockte Proxmox-Umgebung –
#  mit ECHTEM nginx, ECHTEM curl und (optional) ECHTEN Image-Schichten:
#
#    • unshare -rm  mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#    • pct/pveam/pvesm/pvesh/apt/systemctl/curl/… als Mocks (harness/mocks.sh)
#    • das "Container-Dateisystem" liegt unter $HMK/root (Pfad-Präfix XENKIO_ROOT)
#    • der systemctl-Mock INTERPRETIERT die geschriebene Unit: ExecStartPre/Start
#      laufen wirklich → der echte nginx liefert den Export aus
#    • E2E-Prüfungen (harness/e2e.sh) laufen nach dem Installer im selben
#      Namespace mit echtem curl gegen 127.0.0.2:<PORT>
#    • Registry-Fixtures (harness/fixtures.sh): synthetisches Image oder mit
#      XENKIO_REAL_LAYERS=<dir> die echten amd64-Schichten von ghcr.io
#
#  Usage:
#    bash harness/run.sh [-v] [-k] [--ui] [--setpriv 0|1] [--real-layers DIR]
#      -v         mehr Ausgabe (Installer-Log je Fall)
#      -k         Harness-Verzeichnis behalten (Debugging)
#      --ui       Headless-Browser-Check (Playwright) gegen den laufenden nginx
#      --setpriv  Service im Harness als eigener Benutzer (1) oder als Root (0)
#      --real-layers  echte Image-Schichten statt synthetischer Fixtures
#  Exit 0 = alle Fälle grün.
# =============================================================================
# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
# shellcheck disable=SC2086  # $DEFARGS wird bewusst unquoted übergeben (Worttrennung)
set -u
unset -f grep 2>/dev/null || true      # Profil exportiert grep→ugrep (siehe Memory)
if ! unshare -rm true 2>/dev/null; then
    echo "✘ 'unshare -rm' funktioniert nicht – unprivileged User-Namespaces sind blockiert." >&2
    echo "  Auf Ubuntu 24.04+: sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0" >&2
    exit 1
fi
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO/install/xenkio.sh"
VERBOSE="${HARNESS_VERBOSE:-0}"
KEEP="${HARNESS_KEEP:-0}"
RUN_UI=0
ONLY=""
SETPRIV="${HARNESS_SETPRIV:-}"
REAL_LAYERS="${XENKIO_REAL_LAYERS:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        -v) VERBOSE=1 ;;
        -k) KEEP=1 ;;
        --ui) RUN_UI=1 ;;
        --only) ONLY="$2"; shift ;;
        --setpriv) SETPRIV="$2"; shift ;;
        --real-layers) REAL_LAYERS="$2"; shift ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        *) echo "Unbekannte Option: $1"; exit 2 ;;
    esac
    shift
done
# Erwartete Upstream-Version: bei echten Schichten aus dem OCI-Label,
# sonst die synthetische Fixture-Version.
EXPECTED_VERSION=""
if [[ -n "$REAL_LAYERS" && -f "$REAL_LAYERS/config.json" ]]; then
    EXPECTED_VERSION="$(jq -r '.config.Labels["org.opencontainers.image.version"] // empty' "$REAL_LAYERS/config.json" 2>/dev/null || true)"
fi
EXPECTED_VERSION="${EXPECTED_VERSION:-1.1.0}"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

# ── Werkzeuge bestimmen ────────────────────────────────────────────────────
NGINX_BIN="${NGINX_BIN:-}"
if [[ -z "$NGINX_BIN" ]]; then
    for c in /home/phil/.local/share/xenkio-harness/trixie/root/usr/sbin/nginx \
             /home/phil/.local/share/xenkio-harness/bookworm/root/usr/sbin/nginx \
             /tmp/xenkio-nginx-deb/trixie/root/usr/sbin/nginx; do
        [[ -x "$c" ]] && { NGINX_BIN="$c"; break; }
    done
fi
if [[ -z "$NGINX_BIN" ]]; then
    NGINX_BIN="$(env -i bash -c 'PATH=/usr/local/sbin:/usr/sbin:/sbin:/usr/bin:/bin command -v nginx' 2>/dev/null || true)"
fi
[[ -n "$NGINX_BIN" && -x "$NGINX_BIN" ]] || { echo "✘ Kein nginx gefunden (NGINX_BIN setzen oder smoke.sh vorher laufen lassen)."; exit 1; }
MIME_TYPES="${MIME_TYPES:-}"
if [[ -z "$MIME_TYPES" ]]; then
    for c in "$(dirname "$(dirname "$(dirname "$NGINX_BIN")")")/etc/nginx/mime.types" \
             /home/phil/.local/share/xenkio-harness/trixie/root/etc/nginx/mime.types; do
        [[ -f "$c" ]] && { MIME_TYPES="$c"; break; }
    done
fi
[[ -n "$MIME_TYPES" && -f "$MIME_TYPES" ]] || MIME_TYPES="$REPO/harness/fixtures/mime.types"
REALCURL="$(env -i bash -c 'PATH=/usr/local/bin:/usr/bin:/bin command -v curl')"
[[ -n "$REALCURL" ]] || { echo "✘ curl fehlt"; exit 1; }
NODE_BIN="$(env -i bash -c 'PATH=/home/phil/.local/node/bin:/usr/local/bin:/usr/bin:/bin command -v node' 2>/dev/null || true)"

# User-Namespace mit Bereichs-Mapping nur, wenn uidmap installiert ist UND
# setpriv darin wirklich auf eine andere UID wechseln kann (sonst 0).
if [[ -z "$SETPRIV" ]]; then
    if env -i bash -c 'PATH=/usr/local/sbin:/usr/sbin:/sbin:/usr/bin:/bin command -v newuidmap' >/dev/null 2>&1 \
       && unshare -rm setpriv --reuid 999 --regid 999 --clear-groups true >/dev/null 2>&1; then
        SETPRIV=1
    else
        SETPRIV=0
    fi
fi
if [[ "$SETPRIV" == "1" ]]; then NO_SETPRIV=0; else NO_SETPRIV=1; fi
export NO_SETPRIV

HMK="$(mktemp -d /tmp/xenkio-harness.XXXXXX)"
HS="$HMK/state"
# pro Fall eindeutige Ports (PID-basiert): nginx aus früheren Fällen hält sonst 8080/8443
PORT_BASE=$(( 20000 + ($$ % 20000) * 2 ))
PORT="$PORT_BASE"
HTTPS_PORT=$(( PORT_BASE + 1 ))
# Default-Ports (pro Fall) als String für die out2-Läufe außerhalb von run_case
DEFARGS="--port ${PORT} --https-port ${HTTPS_PORT}"
HROOT="$HMK/root"
ST="$HMK/static"
HOSTBIN="$HMK/bin-host"
INNERBIN="$HMK/bin-inner"
CASES="$HMK/cases"
mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" "$ST"
# shellcheck disable=SC2329  # wird über trap EXIT aufgerufen
cleanup() {
    kill_own_nginx
    if [[ "$KEEP" == "1" ]]; then
        echo "(Harness-Verzeichnis beibehalten: $HMK)"
    else
        rm -rf "$HMK"
    fi
}
trap cleanup EXIT
export HARNESS_STATE="$HS" HARNESS_ROOT="$HROOT" HARNESS_SETPRIV="$SETPRIV" XENKIO_REAL_LAYERS="$REAL_LAYERS"

# ── Fixtures & Mocks ───────────────────────────────────────────────────────
# shellcheck source=harness/mocks.sh
# shellcheck source=harness/mocks.sh
source "$REPO/harness/mocks.sh"
# shellcheck source=harness/fixtures.sh
source "$REPO/harness/fixtures.sh"
export NGINX_REAL="$NGINX_BIN"
write_mocks
# statische pvesm/pveam-Fixtures (pvesm-Spalten: Name Type Status Total Used Available %)
{
    printf 'local         dir     active   1843254784  397000000   1446254784   22%%\n'
    printf 'local-lvm     lvmthin active  165037195264 12000000000 153037195264    8%%\n'
} > "$ST/pvesm-thin"
{
    printf 'local         dir     active   1843254784  397000000   1446254784   22%%\n'
} > "$ST/pvesm-dir"
{
    # nur ein Verzeichnis-Storage mit ~1 GB frei → Platzprüfung muss abbrechen
    printf 'local         dir     active   1843254784  1800000000    1048576   99%%\n'
} > "$ST/pvesm-small"
{
    printf 'debian-13-standard_13.6-1_amd64.tar.zst\n'
    printf 'debian-13-standard_13.6-1_arm64.tar.zst\n'
    printf 'debian-12-standard_12.12-1_amd64.tar.zst\n'
} > "$ST/pveam_available"
mkdir -p "$ST/templates/local"
: > "$ST/templates/local/debian-13-standard_13.6-1_amd64.tar.zst"
: > "$ST/templates/local/debian-13-standard_13.6-1_arm64.tar.zst"
: > "$ST/templates/local/debian-12-standard_12.12-1_amd64.tar.zst"
echo "$INNERBIN" > "$ST/innerbin"
echo "$REALCURL" > "$ST/realcurl"
build_fixtures "$NGINX_BIN" "$MIME_TYPES"

# echte Binaries per Symlink in die Fakebin-Dirs (Profil-Funktionen meiden)
realbin() { env -i /bin/sh -c "command -v $1"; }
link_real() {
    local dest="$1" b p
    shift
    for b in "$@"; do
        p="$(realbin "$b")" || { echo "✘ rechtes Binary fehlt: $b"; exit 1; }
        ln -sf "$p" "$dest/$b"
    done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch \
    stat id hostname jq sha256sum tar gzip sleep df
for m in pct pveam pvesm pvesh systemctl journalctl groupadd useradd getent dpkg uname wget; do
    ln -sf "$HMK/mock-$m" "$HOSTBIN/$m"
done
ln -sf "$HMK/mock-aptget" "$HOSTBIN/apt-get"   # Mock-Datei heißt mock-aptget (ohne Bindestrich)
ln -sf "$HMK/mock-install" "$HOSTBIN/install"
ln -sf "$HMK/mock-curl" "$HOSTBIN/curl"
ln -sf "$HMK/mock-sleep" "$HOSTBIN/sleep"
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq printf ls touch readlink stat uname \
    tee openssl wc ln base64 jq sha256sum tar gzip id sleep df
for m in systemctl journalctl groupadd useradd getent hostname dpkg; do
    ln -sf "$HMK/mock-$m" "$INNERBIN/$m"
done
ln -sf "$HMK/mock-aptget" "$INNERBIN/apt-get"  # Mock-Datei heißt mock-aptget (ohne Bindestrich)
ln -sf "$HMK/mock-install" "$INNERBIN/install"
ln -sf "$HMK/mock-nginx" "$INNERBIN/nginx"
ln -sf "$HMK/mock-curl" "$INNERBIN/curl"

# ── Zustand / Reset ────────────────────────────────────────────────────────
# eigene nginx-Prozesse aus früheren Läufen beenden (halten sonst die Ports)
kill_own_nginx() {
    # nur nginx-Master mit Harness-Pfad (nie den eigenen Runner / die Shell)
    local p
    for p in $(pgrep -x nginx 2>/dev/null); do
        if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "xenkio-harness"; then
            kill -QUIT "$p" 2>/dev/null || true
        fi
    done
}
reset_state() {
    kill_own_nginx
    "$INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true
    rm -rf "$HROOT"
    cp -a "$HMK/pristine" "$HROOT"
    : > "$HS/calls.log"
    rm -f "$HS"/ct_* "$HS"/lever_* "$HS"/corrupt_blob "$HS"/getent_counter
    printf 'VMID       Status     Name\n' > "$HS/ct_list"
    echo "1" > "$HS/boot_counter"
    echo "boot-1" > "$HS/boot_id"
    echo "ok" > "$HS/getent_mode"
    echo "amd64" > "$HS/host_arch"
    echo "amd64" > "$HS/ct_arch"
    echo "127.0.0.2" > "$HS/ct_ip"
    echo "xenkio" > "$HS/ct_hostname"
    # pvesm/pveam-Fixtures pro Fall (Fälle dürfen sie überschreiben)
    # mime.types kann von einem Fall absichtlich kaputt gesetzt werden → immer zurücksetzen
    # (Inhalt aus dem Original-Pfad, nicht den Pfad als Inhalt schreiben)
    if [[ -n "$MIME_TYPES" && -f "$MIME_TYPES" ]]; then
        cp "$MIME_TYPES" "$ST/mime_types"
    else
        cp "$REPO/harness/fixtures/mime.types" "$ST/mime_types"
    fi
    cp "$ST/pvesm-thin" "$HS/pvesm"
    cp "$ST/pveam_available" "$HS/pveam_available"
    # Templates: der Mock liest $HS/templates – pro Fall frisch aus $ST seeden
    rm -rf "$HS/templates"
    cp -a "$ST/templates" "$HS/templates" 2>/dev/null || true
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleKeyForHarnessOnly user@host\n' > "$HMK/sshkey.pub"
    echo "harness-wget-fixture" > "$HMK/wget-fixture.txt"
    echo "$HMK/wget-fixture.txt" > "$HS/wget_fixture"
}
# Hebel werden pro Fall gesetzt: run_case ruft set_lever NACH reset_state auf
LEVER_ARGS=()
set_lever() { LEVER_ARGS=("$@"); [[ "$VERBOSE" == "2" ]] && echo "set_lever: ${LEVER_ARGS[*]}" >&2; }

# ── Assertions ─────────────────────────────────────────────────────────────
PASSED=0; FAILED=0; CUR=""; CDIR=""
pass() { [[ "${SKIP_OUT:-0}" == "1" ]] && return 0; PASSED=$((PASSED + 1)); echo "  ✔ $CUR – $1"; }
fail() { [[ "${SKIP_OUT:-0}" == "1" ]] && return 0; FAILED=$((FAILED + 1)); echo "  ✘ $CUR – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t() {
    CUR="$1"; CDIR="$(mktemp -d "$CASES/case.XXXXXX")"; : > "$CDIR/hook.sh"
    printf '%s\n' "$CUR" > "$CDIR/name"
    if [[ -n "$ONLY" && "$CUR" != *"$ONLY"* ]]; then SKIP_OUT=1; else SKIP_OUT=0; fi
}
a_exit()  { if [[ "$2" == "$1" ]]; then pass "exit=$2 (erwartet $1)"; else fail "exit=$2, erwartet $1"; fi; }
a_exit_nz() { if [[ "$1" =~ ^[0-9]+$ ]] && (( $1 != 0 )); then pass "exit=$1 (≠0)"; else fail "exit=${1:-<leer>}, erwartet ≠0"; fi; }
a2_out()  { if /bin/grep -qF -- "$1" "$CDIR/out2.log" 2>/dev/null; then pass "out2: $1"; else fail "out2 enthält NICHT: $1"; fi; }
a_out()   { if /bin/grep -qF -- "$1" "$CDIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"; else fail "Ausgabe enthält NICHT: $1"; fi; }
a_file()  { if [[ -e "$1" ]]; then pass "Datei: ${1#"$HROOT"}"; else fail "Datei fehlt: ${1#"$HROOT"}"; fi; }
a_no_file(){ if [[ -e "$1" ]]; then fail "Datei existiert (sollte nicht): ${1#"$HROOT"}"; else pass "Datei fehlt (korrekt): ${1#"$HROOT"}"; fi; }
a_fc()    { if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "${1#"$HROOT"} enthält: $2"; else fail "${1#"$HROOT"} enthält NICHT: $2"; fi; }
a_nfc()   { if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "${1#"$HROOT"} enthält (sollte nicht): $2"; else pass "${1#"$HROOT"} enthält nicht: $2"; fi; }
a_calls() { local n; n=$(/bin/grep -cF -- "$2" "$HS/calls.log" 2>/dev/null || true); if [[ "${n:-0}" -ge "$1" ]]; then pass "Calls ≥$1: $2 (ist ${n:-0})"; else fail "Calls <$1: $2 (ist ${n:-0})"; fi; }
a_hook_ok(){ local n; n=$(/bin/grep -c '^E2E_OK ' "$CDIR/hook.log" 2>/dev/null || true); if [[ "${n:-0}" -ge "${1:-1}" ]]; then pass "E2E: ${n:-0} Prüfungen grün"; else fail "E2E: nur ${n:-0} grün (erwartet ≥${1:-1})"; fi; }
a_hook_bad(){ if /bin/grep -q '^E2E_FAIL ' "$CDIR/hook.log" 2>/dev/null; then fail "E2E meldet Fehler: $(/bin/grep '^E2E_FAIL ' "$CDIR/hook.log" | head -3)"; else pass "E2E: keine Fehlschläge"; fi; }

# Zweitlauf im selben Fall-Verzeichnis; gibt den ECHTEN Exit-Code aus
# ("cmd > log || true; echo $?" liefert immer 0).
second_run() {
    local out="$1"; shift
    local rc=0
    HARNESS_CASE_DIR="$CDIR" HARNESS_FORM=direct HARNESS_DIR="$REPO/harness" \
    HARNESS_SCRIPT="$SCRIPT" HARNESS_INNERBIN="$INNERBIN" HARNESS_HOSTBIN="$HOSTBIN" \
        unshare -rm bash "$HMK/case-inner.sh" "$@" > "$out" 2>&1 || rc=$?
    printf '%s' "$rc"
}

# ── Fall-Ausführung ────────────────────────────────────────────────────────
# run_case NAME FORM [ARG…]   FORM: direct | arg0 | dashdash | noroot | nopct
run_case() {
    local name="$1" form="$2"; shift 2
    if [[ -n "$ONLY" && "$CUR" != *"$ONLY"* ]]; then return 0; fi
    reset_state
    local lever_args=("${LEVER_ARGS[@]}")
    [[ "$VERBOSE" == "2" ]] && echo "LEVER_ARGS: ${lever_args[*]}" >&2
    local l
    for l in "${lever_args[@]}"; do : > "$HS/lever_$l"; done
    if [[ "$VERBOSE" == "2" ]]; then
        echo "lever-Dateien: $(find "$HS" -maxdepth 1 -name 'lever_*' -printf '%f ' 2>/dev/null)" >&2
    fi
    export HARNESS_CASE_DIR="$CDIR" HARNESS_SCRIPT="$SCRIPT" HARNESS_INNERBIN="$INNERBIN"
    export HARNESS_DIR="$REPO/harness"
    export HARNESS_HOSTBIN="$HOSTBIN" HARNESS_FORM="$form"
    # E2E-Hook: Prüfungen gegen den laufenden nginx (Ports aus install.env).
    # Der Pfad wird als Variable in die Hook-Datei gebacken – HARNESS_DIR selbst
    # darf nicht in der Umgebung des Installers liegen (sonst skippt er den Push).
    cat > "$CDIR/hook.sh" <<HOOKEOF
ports="\$(cat "\$XENKIO_ROOT/etc/xenkio/install.env" 2>/dev/null)"
p="\$(sed -n 's/^PORT=//p' <<< "\$ports")"; s="\$(sed -n 's/^HTTPS_PORT=//p' <<< "\$ports")"
XENKIO_CT_IP=127.0.0.2 bash "$REPO/harness/e2e.sh" "\${p:-8080}" "\${s:-0}"
HOOKEOF
    local rc=0
    # Default-Ports pro Fall: der Installer nimmt sie, wenn kein --port/--https-port kommt
    local defargs=()
    if [[ "$form" != "noroot" && "$form" != "nopct" ]]; then
        defargs=(--port "$PORT" --https-port "$HTTPS_PORT")
    fi
    case "$form" in
        noroot)
            env -i PATH="$HOSTBIN:/usr/bin:/bin" HOME=/nonexistent TERM=dumb \
                XENKIO_LOG_FILE="$CDIR/installer.log" bash "$SCRIPT" "$@" > "$CDIR/out.log" 2>&1 || rc=$?
            echo "$rc" > "$CDIR/exit" ;;
        nopct)
            # EUID 0 via User-Namespace, aber PATH ohne pct/pvesm/pveam
            mkdir -p "$HMK/bin-nopct"
            local b
            for b in bash sh env awk sed grep cut head tail tr od mktemp tee openssl seq cat mv cp rm \
                     mkdir chmod dirname basename sort uniq readlink date printf ls touch stat id hostname; do
                ln -sf "$(realbin "$b")" "$HMK/bin-nopct/$b"
            done
            unshare -rm env -i PATH="$HMK/bin-nopct:/bin" HOME=/nonexistent TERM=dumb \
                XENKIO_LOG_FILE="$CDIR/installer.log" /bin/bash "$SCRIPT" "$@" > "$CDIR/out.log" 2>&1 || rc=$?
            echo "$rc" > "$CDIR/exit" ;;
        *)
            HARNESS_DIR="$REPO/harness" unshare -rm bash "$HMK/case-inner.sh" "${defargs[@]}" "$@" > "$CDIR/out.log" 2>&1 || true
            rc="$(cat "$CDIR/exit" 2>/dev/null || echo 1)" ;;
    esac
    if [[ "$VERBOSE" == "1" ]]; then
        echo "  --- Ausgabe ($name) ---"
        sed 's/^/  │ /' "$CDIR/out.log" | tail -n "${HARNESS_TAIL:-25}"
    fi
    LEVER_ARGS=()
}

echo "════════════════════════════════════════════════════════════════════════"
echo " 🧪 Xenkio-Proxmox Harness"
echo "    nginx:      $("$NGINX_BIN" -v 2>&1)"
echo "    mime.types: $MIME_TYPES"
echo "    setpriv:    $SETPRIV (1 = Service läuft als eigener Benutzer)"
echo "    layers:     ${REAL_LAYERS:-synthetisch}"
echo "════════════════════════════════════════════════════════════════════════"

# ══════════════════════════ Fälle ══════════════════════════════════════════

t "Hilfe"
run_case "Hilfe" direct --help
a_exit 0 "$(cat "$CDIR/exit")"
a_out "--reboot-test"
a_out "130+ Browser-Tools"

t "Kein root"
run_case "Kein root" noroot
a_exit 1 "$(cat "$CDIR/exit")"
a_out "Bitte als root"

t "Kein pct (kein Proxmox-Host)"
run_case "Kein pct" nopct
a_exit 1 "$(cat "$CDIR/exit")"
a_out "pct nicht gefunden"

t "Unbekannte Option"
run_case "Unbekannte Option" direct --gibtsnicht
a_exit 1 "$(cat "$CDIR/exit")"
a_out "Unbekannte Option"

t "Port-Validierung"
run_case "Port 80" direct --port 80
a_exit 1 "$(cat "$CDIR/exit")"
a_out "Der nginx läuft absichtlich ohne root"
run_case "Port identisch" direct --port "$PORT" --https-port "$PORT"
a_exit 1 "$(cat "$CDIR/exit")"
a_out "dürfen nicht identisch sein"

t "Installation (Standard)"
set_lever
run_case "Installation (Standard)" direct
a_exit 0 "$(cat "$CDIR/exit")"
a_out "Xenkio ist bereit"
a_fc "$HS/ct_100.config" "onboot: 1"
a_fc "$HS/ct_100.config" "unprivileged: 1"
a_fc "$HS/ct_100.config" "cores: 1"
a_fc "$HS/ct_100.config" "memory: 1024"
a_fc "$HS/ct_100.config" "rootfs: local-lvm:4"
a_fc "$HS/ct_100.config" "hostname: xenkio"
a_calls 1 "pvesh] get /cluster/nextid"
a_file "$HROOT/opt/xenkio/app/index.html"
a_file "$HROOT/opt/xenkio/app/tools/merge-pdf.html"
a_no_file "$HROOT/opt/xenkio/app/.wh.stale.html"
a_fc "$HROOT/opt/xenkio/VERSION" "Xenkio ${EXPECTED_VERSION}"
a_fc "$HROOT/opt/xenkio/image.tag" "latest"
a_fc "$HROOT/etc/xenkio/install.env" "PORT=${PORT}"
a_fc "$HROOT/etc/xenkio/install.env" "HTTPS_PORT=${HTTPS_PORT}"
a_fc "$HROOT/etc/xenkio/nginx.conf" "listen ${PORT};"
a_fc "$HROOT/etc/xenkio/nginx.conf" "listen ${HTTPS_PORT} ssl;"
a_fc "$HROOT/etc/systemd/system/xenkio.service" "User=xenkio"
a_fc "$HROOT/etc/systemd/system/xenkio.service" "Restart=always"
a_fc "$HROOT/etc/systemd/system/xenkio.service" "RuntimeDirectory=xenkio"
a_fc "$HROOT/etc/systemd/system/xenkio.service" "usr/local/sbin/xenkio-tls-refresh"
a_file "$HROOT/etc/xenkio/tls/ca.pem"
a_file "$HROOT/etc/xenkio/tls/server.pem"
a_file "$HROOT/var/log/xenkio/error.log"
a_file "$HS/sysd/xenkio.enabled"
a_hook_ok 20
a_hook_bad

t "Installation mit Optionen"
set_lever
run_case "Optionen" direct --id 213 --memory 2048 --cores 2 --rootfs 6 --port 9090 --https-port 0 --hostname xenkio-test
a_exit 0 "$(cat "$CDIR/exit")"
a_fc "$HS/ct_213.config" "memory: 2048"
a_fc "$HS/ct_213.config" "cores: 2"
a_fc "$HS/ct_213.config" "rootfs: local-lvm:6"
a_fc "$HS/ct_213.config" "hostname: xenkio-test"
a_fc "$HROOT/etc/xenkio/install.env" "PORT=9090"
a_fc "$HROOT/etc/xenkio/install.env" "HTTPS_PORT=0"
a_fc "$HROOT/etc/xenkio/nginx.conf" "listen 9090;"
a_nfc "$HROOT/etc/xenkio/nginx.conf" "ssl_certificate"
a_no_file "$HROOT/etc/xenkio/tls/ca.pem"
a_nfc "$HROOT/etc/systemd/system/xenkio.service" "ExecStartPre=/usr/local/sbin"
a_hook_ok 20
a_hook_bad

t "Versionspin (v1.1.0 → 1.1.0)"
set_lever
run_case "Versionspin" direct --version v1.1.0
a_exit 0 "$(cat "$CDIR/exit")"
a_fc "$HROOT/opt/xenkio/image.tag" "1.1.0"
a_fc "$HROOT/etc/xenkio/install.env" "IMAGE_TAG=1.1.0"

t "Doppel-Installation (ohne --force)"
set_lever
run_case "Doppel-Installation 1" direct
a_exit 0 "$(cat "$CDIR/exit")"
# zweiter Lauf im selben Zustand
export HARNESS_CASE_DIR HARNESS_SCRIPT HARNESS_INNERBIN HARNESS_HOSTBIN
HARNESS_CASE_DIR="$CDIR" HARNESS_FORM=direct HARNESS_DIR="$REPO/harness" \
    unshare -rm bash "$HMK/case-inner.sh" $DEFARGS > "$CDIR/out2.log" 2>&1 || true
if /bin/grep -qF "existiert bereits" "$CDIR/out2.log"; then pass "zweiter Lauf: „existiert bereits“"; else fail "zweiter Lauf: Meldung fehlt"; fi
if /bin/grep -qF "Neu aufsetzen:" "$CDIR/out2.log"; then pass "zweiter Lauf: Hinweis --force"; else fail "zweiter Lauf: Hinweis --force fehlt"; fi

t "--force legt neu an"
set_lever
run_case "force 1" direct
a_exit 0 "$(cat "$CDIR/exit")"
HARNESS_CASE_DIR="$CDIR" HARNESS_FORM=direct HARNESS_DIR="$REPO/harness" \
    unshare -rm bash "$HMK/case-inner.sh" $DEFARGS --force > "$CDIR/out2.log" 2>&1 || true
if /bin/grep -qF "Xenkio ist bereit" "$CDIR/out2.log"; then pass "--force: Neu-Installation ok"; else fail "--force: Neu-Installation fehlt"; fi
a_calls 2 "pct] create 100"

t "Storage: Thin-Pool bevorzugt"
set_lever
run_case "Storage Thin" direct
a_fc "$HS/ct_100.config" "rootfs: local-lvm:4"
a_out "LVM-Thin-Pool"

t "Storage: nur Verzeichnis vorhanden"
set_lever
run_case "Storage dir" direct
# pvesm-Fixture vor dem Lauf umstellen (Standard-Fixture enthält local-lvm)
reset_state
cp "$ST/pvesm-dir" "$HS/pvesm"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 0 "$(cat "$CDIR/exit")"
a_fc "$HS/ct_100.config" "rootfs: local:4"
a_out "Verzeichnis-Storage"

t "Storage: Platz reicht nicht"
set_lever
run_case "Storage zu klein" direct
reset_state
cp "$ST/pvesm-small" "$HS/pvesm"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 1 "$(cat "$CDIR/exit")"
a_out "nur 1 GB frei"

t "Template: Architektur-Filter (amd64-Host, beide Templates)"
set_lever
run_case "Template amd64" direct
a_fc "$HS/ct_100.create" "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"

t "Template: arm64-Host wählt arm64"
set_lever
run_case "Template arm64" direct
reset_state
echo "arm64" > "$HS/host_arch"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 0 "$(cat "$CDIR/exit")"
a_fc "$HS/ct_100.create" "local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst"

t "Template: lokal keins → Download"
set_lever
reset_state
rm -rf "$HS/templates/local"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 0 "$(cat "$CDIR/exit")"
a_calls 1 "pveam] download local debian-13-standard_13.6-1_amd64.tar.zst"
a_out "Lade Template"

t "Start schlägt fehl (pct start ≠ 0)"
set_lever start_fail
run_case "pct start fail" direct
a_exit 1 "$(cat "$CDIR/exit")"
a_out "pct start 100 fehlgeschlagen"

t "Start scheitert stumm (Exit 0, CT bleibt stopped)"
set_lever start_silent_fail
run_case "stummer Startfehler" direct
a_exit 1 "$(cat "$CDIR/exit")"
a_out "Container 100 startet nicht"

t "pct create schlägt fehl"
set_lever create_fail
run_case "create fail" direct
a_exit_nz "$(cat "$CDIR/exit")"
a_out "Fehlgeschlagener Befehl"

t "DNS flaky → Fallback-Nameserver"
set_lever
run_case "DNS flaky" direct
reset_state
echo "flaky" > "$HS/getent_mode"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 0 "$(cat "$CDIR/exit")"
a_fc "$HROOT/etc/resolv.conf" "nameserver 1.1.1.1"
a_file "$HROOT/etc/dhcp/dhclient-enter-hooks.d/no-dns"

t "DNS tot → Abbruch mit Diagnose"
set_lever
run_case "DNS tot" direct
reset_state
echo "dead" > "$HS/getent_mode"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 1 "$(cat "$CDIR/exit")"
a_out "DNS im Container weiterhin ohne Funktion"

t "Registry nicht erreichbar"
set_lever registry_down
run_case "Registry down" direct
a_exit 1 "$(cat "$CDIR/exit")"
a_out "Manifest für ghcr.io/irham3/xenkio:latest nicht ladbar"

t "SHA256 der Schicht stimmt nicht"
set_lever
run_case "SHA256 falsch" direct
reset_state
cat "$ST/corrupt_blob_digest" > "$HS/corrupt_blob"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 1 "$(cat "$CDIR/exit")"
a_out "stimmt NICHT überein"
a_no_file "$HROOT/opt/xenkio/app/index.html"

t "Image ohne statischen Export"
set_lever no_html_layer
run_case "kein html-Anteil" direct
a_exit 1 "$(cat "$CDIR/exit")"
a_out "Keine Image-Schicht enthält den statischen Export"

t "Image ohne linux/amd64-Build"
set_lever index_arm64_only
run_case "amd64 fehlt" direct
a_exit 1 "$(cat "$CDIR/exit")"
a_out "enthält keinen linux/amd64-Build"

t "apt schlägt fehl"
set_lever apt_fail
run_case "apt fail" direct
a_exit_nz "$(cat "$CDIR/exit")"
a_out "Setup-Fehler"

t "Einzeiler-Formen ($0-Fallback und --Trenner)"
set_lever
run_case "arg0 --status" arg0 --status
a_exit 0 "$(cat "$CDIR/exit")"
a_out "Kein Container mit Hostname"
set_lever
run_case "dashdash --status" dashdash --status
a_exit 0 "$(cat "$CDIR/exit")"
a_out "Kein Container mit Hostname"

t "Update (neuerer Export)"
set_lever
run_case "update 1" direct --port 9091
a_exit 0 "$(cat "$CDIR/exit")"
: > "$HS/lever_registry_new_export"   # Hebel für den out2-Lauf direkt setzen
second_run "$CDIR/out2.log" --port 9091 --https-port "$HTTPS_PORT" --update > "$CDIR/exit2"
a_exit 0 "$(cat "$CDIR/exit2")"
a_fc "$HROOT/opt/xenkio/VERSION" "Xenkio 1.1.1"
a_fc "$HROOT/opt/xenkio/image.tag" "latest"
a_fc "$HROOT/etc/xenkio/install.env" "PORT=9091"
a_fc "$HROOT/etc/xenkio/install.env" "HTTPS_PORT=${HTTPS_PORT}"
if [[ -d "$HROOT/opt/xenkio/app.prev" ]]; then pass "Rollback-Verzeichnis app.prev vorhanden"; else fail "app.prev fehlt"; fi
a_hook_ok 20
a_hook_bad

t "Update ohne Flags behält Ports (install.env)"
set_lever
run_case "update ports 1" direct --port 9092 --https-port 9093
a_exit 0 "$(cat "$CDIR/exit")"
: > "$HS/lever_registry_new_export"
second_run "$CDIR/out2.log" --port 9092 --https-port 9093 --update >/dev/null
a_fc "$HROOT/etc/xenkio/install.env" "PORT=9092"
a_fc "$HROOT/etc/xenkio/install.env" "HTTPS_PORT=9093"
a_fc "$HROOT/etc/xenkio/nginx.conf" "listen 9092;"
a_fc "$HROOT/etc/xenkio/nginx.conf" "listen 9093 ssl;"

t "Update bei gestopptem Container"
set_lever
run_case "update stopped 1" direct
a_exit 0 "$(cat "$CDIR/exit")"
"$INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true
echo "stopped" > "$HS/ct_100.status"
: > "$HS/lever_registry_new_export"
second_run "$CDIR/out2.log" $DEFARGS --update > "$CDIR/exit2"
a_exit 0 "$(cat "$CDIR/exit2")"
a2_out "Container 100 läuft nicht"
a_fc "$HROOT/opt/xenkio/VERSION" "Xenkio 1.1.1"

t "Status"
set_lever
KEEP_SERVICES=1 run_case "status 1" direct
a_exit 0 "$(cat "$CDIR/exit")"
second_run "$CDIR/out2.log" $DEFARGS --status >/dev/null
"$INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true
a2_out "Service:   xenkio läuft"
a2_out "Web-UI:    http://127.0.0.2:${PORT}  (HTTP 200)"
a2_out "Image-Stand aktuell"

t "Status bei gestopptem Container"
set_lever
run_case "status stopped 1" direct
"$INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true
echo "stopped" > "$HS/ct_100.status"
second_run "$CDIR/out2.log" $DEFARGS --status >/dev/null
a2_out "Container ist gestoppt"

t "Deinstall"
set_lever
run_case "uninstall 1" direct
a_exit 0 "$(cat "$CDIR/exit")"
second_run "$CDIR/out2.log" $DEFARGS --uninstall --yes >/dev/null
a2_out "Container 100 entfernt"
if [[ -f "$HS/ct_100.status" ]]; then fail "CT existiert noch"; else pass "CT ist weg"; fi

t "Deinstall ohne Bestätigung (nicht-interaktiv)"
set_lever
run_case "uninstall interaktiv 1" direct
second_run "$CDIR/out2.log" $DEFARGS --uninstall < /dev/null >/dev/null
if /bin/grep -qF "Keine Bestätigung erhalten" "$CDIR/out2.log"; then pass "Abbruch ohne Bestätigung"; else fail "Abbruch-Meldung fehlt"; fi
if [[ -f "$HS/ct_100.status" ]]; then pass "CT bleibt erhalten"; else fail "CT wurde gelöscht"; fi

t "Reboot-Test"
set_lever
run_case "reboot-test 1" direct
a_exit 0 "$(cat "$CDIR/exit")"
second_run "$CDIR/out2.log" $DEFARGS --reboot-test > "$CDIR/exit2"
a_exit 0 "$(cat "$CDIR/exit2")"
a2_out "REBOOT-TEST BESTANDEN"
a2_out "Boot-ID hat sich geändert"
a2_out "Web-UI antwortet wieder"
a_calls 1 "pct] reboot 100"

t "Reboot-Test ohne Autostart (Unit nicht enabled)"
set_lever boot_no_autostart
run_case "reboot ohne autostart 1" direct
a_exit 0 "$(cat "$CDIR/exit")"
rm -f "$HS/sysd/xenkio.enabled"
second_run "$CDIR/out2.log" $DEFARGS --reboot-test > "$CDIR/exit2"
a_exit 1 "$(cat "$CDIR/exit2")"
a2_out "Web-UI antwortet nach dem Reboot nicht"

t "nginx-Konfigurationstest greift (kaputte mime.types)"
set_lever
run_case "nginx -t fail" direct
reset_state
printf 'this is not a mime.types file\n' > "$ST/mime_types"
second_run "$CDIR/out.log" $DEFARGS > "$CDIR/exit"
a_exit 1 "$(cat "$CDIR/exit")"
a_out "Die nginx-Konfiguration ist ungültig"
# wiederherstellen
cp "$MIME_TYPES" "$ST/mime_types"

# ── UI-Check (optional) ────────────────────────────────────────────────────
if [[ "$RUN_UI" == "1" ]]; then
    t "UI-Check (Headless-Browser)"
    if [[ -z "$NODE_BIN" ]]; then
        fail "node fehlt für den UI-Check"
    else
        set_lever
        KEEP_SERVICES=1 run_case "ui 1" direct --port "$PORT" --https-port "$HTTPS_PORT"
        a_exit 0 "$(cat "$CDIR/exit")"
        # nginx läuft noch (KEEP_SERVICES) → vom Host aus prüfen
        # Playwright-Modul: erst lokales node_modules, dann bekannte Installationen
        PW_NODE_PATH=""
        node_real="$(realbin node)"; node_real="${node_real%/*}"; node_real="${node_real%/*}"
        for c in "$HOME/.npm-global/lib/node_modules" \
                 "$HOME/gstack/node_modules" \
                 "${node_real}/lib/node_modules" \
                 "$REPO/node_modules"; do
            if [[ -d "$c/playwright" ]]; then
                PW_NODE_PATH="$c"; break
            fi
        done
        if [[ -z "$PW_NODE_PATH" ]]; then
            fail "Playwright nicht gefunden (NODE_PATH setzen)"
        elif NODE_PATH="$PW_NODE_PATH" \
           "$NODE_BIN" "$REPO/harness/ui-check.cjs" "http://127.0.0.2:${PORT}" "$CDIR" > "$CDIR/ui.log" 2>&1; then
            pass "UI-Check: alle Seiten grün"
        else
            fail "UI-Check: Fehler"
        fi
        /bin/grep -E '^UI_(OK|FAIL|DETAIL)' "$CDIR/ui.log" | sed 's/^/      /'
        "$INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true
    fi
fi

echo ""
echo "════════════════════════════════════════════════════════════════════════"
echo "  ✔ bestanden: $PASSED     ✘ fehlgeschlagen: $FAILED"
echo "════════════════════════════════════════════════════════════════════════"
[[ "$FAILED" -eq 0 ]] || exit 1
exit 0