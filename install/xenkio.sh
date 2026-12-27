#!/usr/bin/env bash
# =============================================================================
#  🧰 Xenkio – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/xenkio-server
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Xenkio (https://github.com/irham3/xenkio, AGPL-3.0): 130+ Browser-Tools für
#  PDF, Bilder, Video, Text und Code – ohne Konto, ohne Uploads; die Dateien
#  werden im Browser verarbeitet.
#
#  Xenkio ist eine statische Web-App (Next.js/React, statischer Export). Der
#  Installer lädt den offiziellen Export aus dem Docker-Image auf ghcr.io –
#  OHNE Docker-Daemon: Image-Schichten per Registry-API, jede Schicht gegen
#  ihren SHA256-Digest geprüft – und liefert ihn mit nginx unter dem Benutzer
#  "xenkio" (nie root) als systemd-Service aus. Kein Node, kein Docker im CT.
#
#  HTTP:   http://<CT-IP>:8080    (Standard)
#  HTTPS:  https://<CT-IP>:8443   (Mini-CA im Container – Kopieren, Kamera und
#          Mikrofon brauchen einen "Secure Context", den http:// im LAN nicht bietet)
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/xenkio-server/main/install/xenkio.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 213 --memory 2048 --port 8080
#
#  Update / Deinstall / Status / Reboot-Test / Debug:
#    ... " --update  |  ... " --uninstall  |  ... " --status  |  ... " --reboot-test  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) und Emojis sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"   # wird in --status/-Logs ausgegeben – hilft bei Fehlersuche
APP_NAME="xenkio"
UPSTREAM_OWNER="irham3"
UPSTREAM_REPO="xenkio"
IMAGE="ghcr.io/${UPSTREAM_OWNER}/${UPSTREAM_REPO}"
IMAGE_TAG="latest"          # --version 1.1.0 pinnt einen Image-Tag (v1.1.0 wird akzeptiert)
CT_ID=""                    # leer = nächste freie ID (pvesh get /cluster/nextid)
CT_HOSTNAME="xenkio"
CT_STORAGE=""               # leer = automatisch (LVM-Thin-Pool bevorzugt, nie die Host-Root-Platte)
CT_ROOTFS=4                 # GB – Debian-Basis + nginx + ca. 64 MB statischer Export
CT_CORES=1
CT_MEMORY=1024              # MB – nginx liefert statische Dateien, das reicht reichlich
CT_SWAP=256
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""               # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""              # leer = automatisch generieren
CT_SSHKEY=""                # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""
PORT=8080                   # HTTP-Port der Web-UI (>= 1024, der Service läuft ohne root)
HTTPS_PORT=8443             # HTTPS-Port mit lokalem Mini-CA-Zertifikat; 0 = kein HTTPS
CT_TEMPLATE=""              # leer = automatisch (debian-13/12, passend zur Host-Architektur)
TEMPLATE_STORAGE="local"
APP_USER="xenkio"           # Systembenutzer im Container (nicht root)
MODE="install"
PORT_SET=false
HTTPS_PORT_SET=false
VERSION_SET=false
FORCE_RECREATE=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
REBOOT_TEST=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="${XENKIO_LOG_FILE:-/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log}"
# Der fertige Einzeiler für Hinweise/Fehlerausgaben – exakt kopierbar (Optionen
# hinter dem schließenden Anführungszeichen; der Installer erkennt sie via $0-Fallback)
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/xenkio-server/main/install/xenkio.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerer TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    # `exec > >(tee …)` ist ein Prozess-Substitutions-Hintergrundjob: ohne
    # Flush-Chance kann der letzte Puffer (Summary!) beim Verlassen verloren gehen.
    sleep 0.3 2>/dev/null || true
}
trap cleanup EXIT

# Gibt bei Fehlern die KOMPLETTE Fehlerkette aus: Zeile, Befehl, Exit-Code,
# letzte Logzeilen sowie die Container-Diagnose (Setup-Log, Service-Journal,
# nginx-Konfigtest, error.log), falls schon ein Container existiert.
on_error() {
    local ec=$1 line=$2 cmd=$3
    trap - ERR
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    err "Modus: ${MODE}   CT-ID: ${CT_ID:-<noch nicht vergeben>}   Hostname: ${CT_HOSTNAME}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte 30 Logzeilen (${LOG_FILE}):"
        tail -n 30 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ "${CT_ID:-}" =~ ^[0-9]+$ ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Diagnose (CT ${CT_ID}):"
        collect_ct_diag "$CT_ID" | sed 's/^/    /' || true
        info "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
        info "Aufräumen: pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
    fi
    info "Vollständiges Log: ${LOG_FILE}"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# Vollständige Diagnose aus dem Container (wird bei jedem Fehler mit ausgegeben).
# shellcheck disable=SC2016  # Absicht: das innere Script wird im Container expandiert
collect_ct_diag() {
    pct exec "$1" -- bash -c '
        echo "--- /var/log/xenkio-setup.log (letzte 40 Zeilen) ---"
        tail -n 40 /var/log/xenkio-setup.log 2>/dev/null
        echo "--- systemctl status xenkio ---"
        systemctl status xenkio --no-pager -l 2>&1 | tail -n 25
        echo "--- journalctl -u xenkio (letzte 30 Zeilen) ---"
        journalctl -u xenkio --no-pager -n 30 2>&1
        echo "--- nginx -t als Service-Benutzer (Uid aus /etc/passwd) ---"
        uid=$(awk -F: "\$1==\"xenkio\" {print \$3}" /etc/passwd)
        if [ -n "$uid" ] && command -v setpriv >/dev/null 2>&1; then
            setpriv --reuid "$uid" --regid "$uid" --clear-groups /usr/sbin/nginx -t -c /etc/xenkio/nginx.conf 2>&1
        else
            /usr/sbin/nginx -t -c /etc/xenkio/nginx.conf 2>&1
        fi
        echo "--- /var/log/xenkio/error.log (letzte 15 Zeilen) ---"
        tail -n 15 /var/log/xenkio/error.log 2>/dev/null
        echo "--- Speicherplatz ---"
        df -h / | tail -n 1
    ' 2>&1 || true
}

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
# (Vor parse_args, damit --debug selbst noch mitgetraced wird.)
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
host_arch() {
    # Host-Architektur auf Image-/Template-Suffixe mappen (auf einem x86-Host darf
    # NIE ein arm64-Template gewählt werden, auch wenn es die neuere Version trägt).
    local a=""
    a="$(dpkg --print-architecture 2>/dev/null || true)"
    case "$a" in
        amd64|arm64) echo "$a"; return 0 ;;
    esac
    case "$(uname -m 2>/dev/null || true)" in
        x86_64)         echo "amd64" ;;
        aarch64|arm64)  echo "arm64" ;;
        *)              echo "" ;;
    esac
}

# Wandelt eine pvesm-Größenangabe in ganze GB. Akzeptiert nackte Zahlen
# (= KB, so liefert es pvesm in Pipes) und human-readable ("157.00 GiB",
# "1.2TiB"). Bei Nachkommastellen wird abgerundet – die Platzprüfung bleibt
# so auf der sicheren Seite.
to_gb() {
    local raw num unit
    raw="$(printf '%s' "${1:-}" | tr -d ' ')"
    num="${raw%%[!0-9]*}"
    unit="${raw#"$num"}"
    unit="${unit#"${unit%%[!0-9.]*}"}"
    if [[ -z "$num" ]]; then
        echo 0
        return 0
    fi
    case "${unit^^}" in
        ""|K|KB|KIB)   echo $(( 10#$num / 1024 / 1024 )) ;;
        M|MB|MIB)      echo $(( 10#$num / 1024 )) ;;
        G|GB|GIB)      echo "$num" ;;
        T|TB|TIB)      echo $(( 10#$num * 1024 )) ;;
        *)             echo 0 ;;
    esac
}

template_cached() {
    pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' | grep -qxF -- "$1"
}

prepare_template() {
    local arch avail
    arch="$(host_arch)"
    if [[ -z "$arch" ]]; then
        die "Host-Architektur nicht erkennbar – Template mit --template NAME selbst angeben."
    fi
    info "Host-Architektur: ${arch}"

    if [[ -n "$CT_TEMPLATE" ]]; then
        template_cached "$CT_TEMPLATE" || die "Template '${CT_TEMPLATE}' nicht im Storage '${TEMPLATE_STORAGE}' (prüfen: pveam list ${TEMPLATE_STORAGE})."
        ok "Template (explizit): ${CT_TEMPLATE}"
        return 0
    fi

    # Grube (arm64-Falle): Arch-Filter ist Pflicht – im Cache können arm64- UND
    # amd64-Templates liegen, und sort -rV würde arm64 bevorzugen (unbootbar auf amd64).
    avail="$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '{print $1}' | sed 's|.*/||' || true)"
    CT_TEMPLATE="$(printf '%s\n' "$avail" | grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar\.(zst|gz)" | sort -rV | head -n 1 || true)"
    if [[ -z "$CT_TEMPLATE" ]]; then
        info "Kein Debian-Template für ${arch} lokal vorhanden – aktualisiere pveam und lade es herunter ..."
        pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – fahre mit dem lokalen Index fort."
        avail="$(pveam available --section system 2>/dev/null | awk '{print $2}' | sed 's|.*/||' || true)"
        if [[ -z "$avail" ]]; then
            avail="$(pveam available 2>/dev/null | awk '{print $2}' | sed 's|.*/||' || true)"
        fi
        CT_TEMPLATE="$(printf '%s\n' "$avail" | grep -oE "debian-1[23]-standard[^ ]*_${arch}\.tar\.(zst|gz)" | sort -rV | head -n 1 || true)"
        if [[ -z "$CT_TEMPLATE" ]]; then
            die "Kein debian-13/12-standard-Template für ${arch} in 'pveam available' gefunden.\n  Prüfen: pveam available | grep debian"
        fi
        info "Lade Template ${CT_TEMPLATE} (einmalig) ..."
        pveam download "$TEMPLATE_STORAGE" "$CT_TEMPLATE" >/dev/null \
            || die "pveam download ${CT_TEMPLATE} fehlgeschlagen (Platz / Content 'vztmpl' im Storage ${TEMPLATE_STORAGE}?)."
    fi
    template_cached "$CT_TEMPLATE" || die "Template ${CT_TEMPLATE} nach dem Download nicht in '${TEMPLATE_STORAGE}' gefunden."
    ok "Template: ${CT_TEMPLATE}"
}

# ── Storage-Wahl (Thin-Pool bevorzugt) ─────────────────────────────────────
# Der Host hat eine kleine Root-Platte (dir-Storage) und einen großen LVM-Thin-
# Pool. Neue Container landen deshalb automatisch auf dem Thin-Pool – nie auf
# der Host-Root-Platte. Reihenfolge: lvmthin > zfs/zfspool > lvm > dir (nur aktive).
# pvesm status: Name Type Status Total Used Available %
select_storage() {
    local st kind avail_raw avail_gb
    if [[ -n "$CT_STORAGE" ]]; then
        if ! pvesm status 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx -- "$CT_STORAGE"; then
            die "Storage '${CT_STORAGE}' existiert nicht. Vorhanden:\n$(pvesm status 2>/dev/null | awk 'NR>1 {print "  " $1 " (" $2 ")"}')"
        fi
        ok "Storage (explizit): ${CT_STORAGE}"
        return 0
    fi
    st="$(pvesm status 2>/dev/null || true)"
    if [[ -z "$st" ]]; then
        CT_STORAGE="local-lvm"
        warn "pvesm status lieferte nichts – verwende ${CT_STORAGE} (bitte prüfen)."
        return 0
    fi
    kind="LVM-Thin-Pool"
    CT_STORAGE="$(awk 'NR>1 && $2=="lvmthin" && $3=="active" {print $1; exit}' <<< "$st")"
    if [[ -z "$CT_STORAGE" ]]; then
        kind="ZFS-Pool"
        CT_STORAGE="$(awk 'NR>1 && ($2=="zfspool" || $2=="zfs") && $3=="active" {print $1; exit}' <<< "$st")"
    fi
    if [[ -z "$CT_STORAGE" ]]; then
        kind="LVM"
        CT_STORAGE="$(awk 'NR>1 && $2=="lvm" && $3=="active" {print $1; exit}' <<< "$st")"
    fi
    if [[ -z "$CT_STORAGE" ]]; then
        kind="Verzeichnis-Storage"
        CT_STORAGE="$(awk 'NR>1 && $2=="dir" && $3=="active" {print $1; exit}' <<< "$st")"
    fi
    if [[ -z "$CT_STORAGE" ]]; then
        CT_STORAGE="local-lvm"
        warn "Kein aktiver Container-Storage erkannt – verwende ${CT_STORAGE}."
        return 0
    fi
    # Platz prüfen: `pvesm status` liefert Available entweder als KB-Zahl oder
    # human-readable – beides muss rechnen.
    avail_raw="$(awk -v n="$CT_STORAGE" 'NR>1 && $1==n {print $6; exit}' <<< "$st")"
    avail_gb="$(to_gb "$avail_raw")"
    if [[ "${avail_gb:-0}" -gt 0 && "$avail_gb" -lt "$CT_ROOTFS" ]]; then
        die "Storage ${CT_STORAGE} hat nur ${avail_gb} GB frei, benötigt werden ${CT_ROOTFS} GB. Anderen Storage mit --storage wählen."
    fi
    ok "Storage: ${CT_STORAGE} (${kind}, ${avail_gb:-?} GB frei) – automatisch gewählt"
}

# Immer die NÄCHSTE freie ID (wie in der PVE-GUI): pvesh liefert die kleinste
# freie VMID. Fallback ohne pvesh: höchste vorhandene VMID + 1.
find_free_id() {
    local id max=100 v _
    id="$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$id" =~ ^[0-9]+$ ]] && (( id >= 100 )); then
        echo "$id"
        return 0
    fi
    while read -r v _; do
        if [[ "$v" =~ ^[0-9]+$ ]] && (( v > max )); then
            max="$v"
        fi
    done < <(pct list 2>/dev/null || true)
    echo $((max + 1))
}

find_ct_id_by_hostname() {
    # Portabel über `pct config` suchen (die Spalten von pct list variieren).
    # Explizite --id gewinnt immer.
    local id _
    if [[ -n "${CT_ID:-}" ]]; then
        pct status "$CT_ID" &>/dev/null || return 1
        echo "$CT_ID"
        return 0
    fi
    while read -r id _; do
        if [[ "$id" =~ ^[0-9]+$ ]] && pct config "$id" 2>/dev/null | grep -qx "hostname: ${CT_HOSTNAME}"; then
            echo "$id"
            return 0
        fi
    done < <(pct list 2>/dev/null || true)
    return 1
}

get_ct_ip() {
    # Grube (pipefail): bei pct-exec-Fehlschlag stirbt die Substitution –
    # deshalb || true INNERHALB von $(). Bei statischer IP direkt nutzen.
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

get_ct_mac() {
    pct config "$1" 2>/dev/null | grep -E '^net0:' | grep -oE ',mac=[0-9A-Fa-f:]{17}' | cut -d= -f2 | tail -n 1 || true
}

get_installed_version() {
    pct exec "$1" -- cat "/opt/${APP_NAME}/VERSION" 2>/dev/null | head -n 1 || true
}

wait_ct_network() {
    # Nach pct start nicht blind sleep 3 (DHCP-Race) – aktiv pollen.
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip="$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
        if [[ -n "$ip" ]]; then
            ok "Container-IP: ${ip}"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP-Adresse bekommen."
            info "Prüfen: pct exec ${id} -- ip a   (Bridge ${CT_BRIDGE}, DHCP im Zielnetz aktiv?)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # IP allein reicht nicht – der Image-Download braucht Namensauflösung.
    # Live-Fall (andere Installer): DNS war FLAKY – ein einzelner getent-Erfolg
    # reichte, Stunden später war wieder alles tot. Deshalb: 3 Erfolge in Folge
    # verlangen; eine einzige Störung → Fallback-Nameserver schreiben.
    local id="$1" ok_count=0 tries=0 host_ns ns_list
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts ghcr.io >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    # Fallback: erster Nicht-Loopback-Nameserver des Hosts + öffentliche Resolver
    host_ns="$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -n 1 || true)"
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="${host_ns} ${ns_list}"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver (${ns_list}) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' ${ns_list} > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "# xenkio: resolv.conf nicht von DHCP ueberschreiben lassen\nmake_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts ghcr.io >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfen: pct exec ${id} -- cat /etc/resolv.conf && pct exec ${id} -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    # Verwaltungs-Pfade müssen einen GESTOPPTEN CT selbst starten – pct exec auf
    # gestopptem CT scheitert kryptisch (Exit 255).
    local ct_id="$1" state i ip=""
    state="$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)"
    if [[ "$state" == "running" ]]; then
        return 0
    fi
    warn "Container ${ct_id} läuft nicht (Status: ${state:-unbekannt}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -n 2; then
        die "Container ${ct_id} konnte nicht gestartet werden.\n  Manuell prüfen: pct start ${ct_id} && pct status ${ct_id}"
    fi
    for i in $(seq 1 60); do
        ip="$(pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip})"
            return 0
        fi
        sleep 1
    done
    die "Container ${ct_id} hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec ${ct_id} -- ip a)"
}

verify_ct_started() {
    # Exit-0-Täuschung: pct start kann Exit 0 liefern, obwohl der Start intern
    # scheitert (z. B. Architektur-Mismatch). Deshalb Status-Check.
    local id="$1" state out=""
    state="$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)"
    if [[ "$state" == "running" ]]; then
        ok "Container ${id} läuft (Status: running)"
        return 0
    fi
    warn "Container ${id} läuft NICHT (Status: ${state:-unbekannt}) – 'pct start' hat ihn nicht gestartet."
    info "Start-Versuch mit vollständiger Fehlerausgabe:"
    out="$(pct start "$id" 2>&1 || true)"
    if [[ -n "$out" ]]; then
        printf '    %s\n' "$out"
    fi
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container ${id} läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container ${id} startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ungleich Host-Architektur ($(host_arch || echo unbekannt)).\n  Aufräumen und neu:  pct destroy ${id} --purge && ${ONE_LINER}"
}

# Digest (sha256:…) des Image-Index zu einem Tag – direkt von ghcr.io, nur wenn
# der Host curl+jq hat. Liefert einen Leerstring, wenn nichts ermittelbar ist.
remote_image_digest() {
    local tag="$1" token=""
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        echo ""
        return 0
    fi
    token="$(curl -fsSL --max-time 15 "https://ghcr.io/token?scope=repository:${UPSTREAM_OWNER}/${UPSTREAM_REPO}:pull&service=ghcr.io" 2>/dev/null \
             | jq -r '.token // .access_token // empty' 2>/dev/null || true)"
    if [[ -z "$token" ]]; then
        echo ""
        return 0
    fi
    curl -fsSI --max-time 15 -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
        "https://ghcr.io/v2/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/manifests/${tag}" 2>/dev/null \
        | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:" {print $2}' | tail -n 1 || true
}

# Gespeicherte Einstellungen (Ports, Image-Tag) aus dem Container lesen – so
# behält --update die beim Install gewählten Ports, wenn sie nicht erneut
# per Flag übergeben werden.
read_stored_settings() {
    local ct_id="$1" line
    while read -r line; do
        case "$line" in
            PORT=*)        if ! $PORT_SET;       then PORT="${line#PORT=}"; fi ;;
            HTTPS_PORT=*)  if ! $HTTPS_PORT_SET; then HTTPS_PORT="${line#HTTPS_PORT=}"; fi ;;
            IMAGE_TAG=*)   if ! $VERSION_SET;    then IMAGE_TAG="${line#IMAGE_TAG=}"; fi ;;
        esac
    done < <(pct exec "$ct_id" -- cat "/etc/${APP_NAME}/install.env" 2>/dev/null || true)
}

# ── Argumente parsen ───────────────────────────────────────────────────────
validate_settings() {
    local v
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1024 || PORT > 65535 )); then
        die "Ungültiger HTTP-Port: '${PORT}' (1024–65535 erwartet, Standard 8080).\n  Der nginx läuft absichtlich ohne root – Ports unter 1024 sind so nicht möglich."
    fi
    if ! [[ "$HTTPS_PORT" =~ ^[0-9]+$ ]] || (( HTTPS_PORT != 0 && (HTTPS_PORT < 1024 || HTTPS_PORT > 65535) )); then
        die "Ungültiger HTTPS-Port: '${HTTPS_PORT}' (0 = aus, sonst 1024–65535, Standard 8443)."
    fi
    if [[ "$HTTPS_PORT" == "$PORT" ]]; then
        die "HTTP- und HTTPS-Port dürfen nicht identisch sein (${PORT})."
    fi
    if ! [[ "$IMAGE_TAG" =~ ^[0-9A-Za-z._-]+$ ]]; then
        die "Ungültige Versions-Angabe: '${IMAGE_TAG}' (erwartet z. B. latest oder 1.1.0)"
    fi
    if [[ "$IMAGE_TAG" =~ ^v[0-9] ]]; then
        IMAGE_TAG="${IMAGE_TAG#v}"   # v1.1.0 (Git-Tag) und 1.1.0 (Image-Tag) sind dasselbe
    fi
    if ! [[ "$CT_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
        die "Ungültiger Hostname: '${CT_HOSTNAME}' (Buchstaben, Ziffern, Bindestrich)"
    fi
    for v in CT_ROOTFS CT_CORES CT_MEMORY CT_SWAP; do
        if ! [[ "${!v}" =~ ^[0-9]+$ ]]; then
            die "Ungültiger Zahlenwert für ${v}: '${!v}'"
        fi
    done
    if [[ "$CT_ROOTFS" -lt 2 ]]; then
        die "Disk zu klein: ${CT_ROOTFS} GB (mindestens 2 GB)."
    fi
    if [[ -n "$CT_ID" ]] && { ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || (( CT_ID < 100 )); }; then
        die "Ungültige Container-ID: '${CT_ID}' (Zahl ab 100)"
    fi
}

parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    # Grube (--): `... " -- --update` belegt $0 mit "--" → extra case.
    local args=("$@")
    if [[ "$0" == -* || "$0" == "--" ]]; then
        args=("$0" "$@")
    fi
    local i=0 modes=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)               CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)         CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)          CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)           CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)            CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)           CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)             CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)           CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)               CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)          CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)         CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)           CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)             PORT="${args[$((i+1))]:-}"; PORT_SET=true; i=$((i+2)) ;;
            --https-port)       HTTPS_PORT="${args[$((i+1))]:-}"; HTTPS_PORT_SET=true; i=$((i+2)) ;;
            --version)          IMAGE_TAG="${args[$((i+1))]:-}"; VERSION_SET=true; i=$((i+2)) ;;
            --template)         CT_TEMPLATE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --template-storage) TEMPLATE_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)            FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)           ASSUME_YES=true; i=$((i+1)) ;;
            --update)           UPDATE=true; MODE="update"; modes=$((modes+1)); i=$((i+1)) ;;
            --uninstall)        UNINSTALL=true; MODE="uninstall"; modes=$((modes+1)); i=$((i+1)) ;;
            --status)           STATUS_CHECK=true; MODE="status"; modes=$((modes+1)); i=$((i+1)) ;;
            --reboot-test)      REBOOT_TEST=true; MODE="reboot-test"; modes=$((modes+1)); i=$((i+1)) ;;
            --debug)            set -x; i=$((i+1)) ;;
            # Nackter `--`-Trenner (`... " -- --update`). WICHTIG: hier das ARRAY
            # hochzählen, NICHT `shift` – shift verschiebt die Funktionsparameter
            # und lässt i unverändert (Endlosschleife).
            --)                 i=$((i+1)) ;;
            --help|-h)          print_help; exit 0 ;;
            *)                  die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    if (( modes > 1 )); then
        die "Die Modi --update, --uninstall, --status und --reboot-test schließen sich gegenseitig aus."
    fi
    validate_settings
}

print_help() {
    cat <<'EOF'
🧰 Xenkio – Proxmox-Installer (130+ Browser-Tools für PDF, Bilder, Video, Text & Code)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/xenkio-server/main/install/xenkio.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 213):
  --id ID               Container-ID (Default: nächste freie ID, wie in der PVE-GUI)
  --hostname NAME       Container-Hostname (Default: xenkio)
  --storage NAME        Storage für rootfs (Default: automatisch – LVM-Thin-Pool bevorzugt)
  --rootfs GB           Disk-Größe (Default: 4)
  --cores N             vCPUs (Default: 1)
  --memory MB           RAM (Default: 1024)
  --swap MB             Swap (Default: 256)
  --bridge BR           Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR             Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW          Gateway für statische IP
  --password PW         Root-Passwort im Container (Default: automatisch generiert)
  --sshkey PFAD/URL     Public Key für ssh-Login als root im Container
  --port PORT           HTTP-Port der Web-UI (Default: 8080; mindestens 1024)
  --https-port PORT     HTTPS-Port mit lokalem Mini-CA-Zertifikat (Default: 8443; 0 = aus)
                        Kopieren, Kamera und Mikrofon brauchen HTTPS – im LAN also diese URL nutzen.
  --version TAG         Fester Image-Tag (Default: latest; z. B. 1.1.0 oder v1.1.0)
  --template NAME       Debian-Template fest vorgeben (Default: automatisch, passend zur Host-Architektur)
  --template-storage S  Storage für das Template (Default: local)
  --force               Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y            Rückfragen überspringen
  --update              Xenkio im bestehenden Container auf den neuesten Image-Stand ziehen
  --uninstall           Container stoppen und löschen
  --status              Status anzeigen (inkl. Update-Hinweis)
  --reboot-test         Container neu starten und Autostart der Web-UI beweisen (mit Logausgabe)
  --debug               Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --reboot-test / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte (Ports, Image, Tag, DNS) kommen als Umgebungsvariablen via
# `pct exec -- env …` in den Container. Das vermeidet Escaping-Gruben komplett.
#
# Die Vorlagen für nginx-Config, systemd-Unit und TLS-Skript liegen inhaltsgleich
# als Referenz im Repo (nginx/xenkio.conf, systemd/xenkio.service,
# systemd/xenkio-tls-refresh) – der Harness prüft, dass beide identisch bleiben.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Xenkio In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_NAME, APP_USER, PORT, HTTPS_PORT, HOST_DNS, IMAGE,
#                    IMAGE_TAG, INSTALLER_VERSION
# (XENKIO_ROOT ist ein Pfad-Präfix für den Test-Harness und im Container nicht gesetzt)
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C   # verhindert perl/locale-Warnungen im frischen Debian-CT
umask 022

err(){ echo -e "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo -e "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_NAME:?APP_NAME fehlt (env)}"
: "${APP_USER:?APP_USER fehlt (env)}"
: "${PORT:?PORT fehlt (env)}"
: "${HTTPS_PORT:?HTTPS_PORT fehlt (env)}"
: "${IMAGE:?IMAGE fehlt (env)}"
: "${IMAGE_TAG:?IMAGE_TAG fehlt (env)}"

ROOT="${XENKIO_ROOT:-}"
BASE="${ROOT}/opt/${APP_NAME}"
# PATH nur ERGÄNZEN (nie überschreiben): pct exec liefert /usr/local/bin|sbin nicht garantiert.
# HARNESS_INNERBIN setzt der Test-Harness (dort liegen die Mocks) – im Container ist er leer.
export PATH="${HARNESS_INNERBIN:+${HARNESS_INNERBIN}:}${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:${ROOT}/usr/sbin:/usr/bin:/sbin:/bin"
APP_DIR="${BASE}/app"
ETC_DIR="${ROOT}/etc/${APP_NAME}"
TLS_DIR="${ETC_DIR}/tls"
LOG_DIR="${ROOT}/var/log/${APP_NAME}"
RUN_DIR="${ROOT}/run/${APP_NAME}"
NGINX_BIN="${ROOT}/usr/sbin/nginx"
TLS_REFRESH_BIN="${ROOT}/usr/local/sbin/${APP_NAME}-tls-refresh"
UNIT_FILE="${ROOT}/etc/systemd/system/${APP_NAME}.service"
APP_UID=""
APP_GID=""
WORK=""

cleanup_inner() {
    if [[ -n "$WORK" && -d "$WORK" ]]; then
        rm -rf "$WORK"
    fi
}
trap cleanup_inner EXIT

# nginx/Kommandos als der Benutzer ausführen, unter dem der Service später läuft
# – so fallen Rechte-Probleme schon bei der Installation auf.
# XENKIO_NO_SETPRIV=1 (setzt der Test-Harness, wenn setpriv im User-Namespace
# nicht auf eine andere UID wechseln kann) überspringt den Wechsel.
as_app_user() {
    if [[ "${XENKIO_NO_SETPRIV:-0}" != "1" ]] && command -v setpriv >/dev/null 2>&1 && [[ -n "$APP_UID" ]]; then
        setpriv --reuid "$APP_UID" --regid "$APP_GID" --clear-groups "$@"
    else
        "$@"
    fi
}

echo ">>> Basis-Pakete installieren (curl, jq, nginx, openssl) – das dauert einen Moment ..."
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl jq nginx openssl zstd
for t in curl jq nginx openssl tar sha256sum; do
    command -v "$t" >/dev/null 2>&1 || die "Werkzeug '${t}' fehlt nach der Paket-Installation – apt-Ausgabe oben prüfen."
done

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
# dhclient-Hook: verhindert, dass Lease-Erneuerungen /etc/resolv.conf überschreiben.
# (chattr +i funktioniert in unprivilegierten LXCs nicht – fehlendes Capability.)
mkdir -p "${ROOT}/etc/dhcp/dhclient-enter-hooks.d"
printf '# %s: resolv.conf nicht von DHCP ueberschreiben lassen\nmake_resolv_conf() { :; }\n' "$APP_NAME" > "${ROOT}/etc/dhcp/dhclient-enter-hooks.d/no-dns"
{
    if [ -n "${HOST_DNS:-}" ]; then
        printf 'nameserver %s\n' "$HOST_DNS"
    fi
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\n'
} > "${ROOT}/etc/resolv.conf"
if ! getent hosts ghcr.io >/dev/null 2>&1; then
    die "DNS im Container defekt – der Image-Download von ghcr.io ist nicht möglich.\n  Debug: cat /etc/resolv.conf && getent hosts ghcr.io"
fi

echo ">>> Benutzer ${APP_USER} und Ordner anlegen ..."
if ! getent group "$APP_USER" >/dev/null 2>&1; then
    groupadd --system "$APP_USER"
fi
if ! id -u "$APP_USER" >/dev/null 2>&1; then
    useradd --system --gid "$APP_USER" --no-create-home --home-dir "$BASE" --shell /usr/sbin/nologin "$APP_USER"
fi
# Numerische IDs aus /etc/passwd zurücklesen: install/chown brauchen so keine
# Namensauflösung, und der Wert bleibt beim Update stabil.
APP_UID="$(awk -F: -v u="$APP_USER" '$1==u {print $3; exit}' "${ROOT}/etc/passwd")"
APP_GID="$(awk -F: -v u="$APP_USER" '$1==u {print $3; exit}' "${ROOT}/etc/group")"
if ! [[ "$APP_UID" =~ ^[0-9]+$ && "$APP_GID" =~ ^[0-9]+$ ]]; then
    die "Benutzer ${APP_USER} wurde angelegt, aber seine UID/GID ist nicht lesbar (/etc/passwd, /etc/group)."
fi
install -d -m 0755 "$BASE" "$ETC_DIR"
install -d -m 0750 -o "$APP_UID" -g "$APP_GID" "$LOG_DIR"
# /run/xenkio: von systemd als RuntimeDirectory bei jedem Start frisch angelegt
install -d -m 0750 -o "$APP_UID" -g "$APP_GID" "$RUN_DIR"
install -d -m 0750 -o "$APP_UID" -g "$APP_GID" "$TLS_DIR"

# ── Registry-Client: Image-Schichten direkt von ghcr.io ───────────────────
echo ">>> Image-Stand bestimmen (${IMAGE}:${IMAGE_TAG}) ..."
ARCH="$(dpkg --print-architecture 2>/dev/null || true)"
case "$ARCH" in
    amd64|arm64) echo "    Architektur: ${ARCH}" ;;
    *) die "Architektur '${ARCH:-unbekannt}' wird vom Xenkio-Image nicht unterstützt (amd64/arm64)." ;;
esac
REPO_PATH="${IMAGE#ghcr.io/}"     # irham3/xenkio
REG_API="https://ghcr.io/v2/${REPO_PATH}"
ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
WORK="$(mktemp -d /tmp/xenkio-pull.XXXXXX)"

reg_curl() { # OUT URL [weitere curl-Argumente] – holt sich jedes Mal einen frischen Anonymous-Token
    local out="$1" url="$2" tok=""
    shift 2
    tok="$(curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
            "https://ghcr.io/token?scope=repository:${REPO_PATH}:pull&service=ghcr.io" \
            | jq -r '.token // .access_token // empty')" || return 1
    if [[ -z "$tok" ]]; then
        return 1
    fi
    curl -fsSL --retry 3 --retry-delay 2 --max-time 600 -H "Authorization: Bearer ${tok}" "$url" -o "$out" "$@"
}

if ! reg_curl "$WORK/index.json" "${REG_API}/manifests/${IMAGE_TAG}" -H "Accept: ${ACCEPT}" -D "$WORK/index.hdr"; then
    die "Manifest für ${IMAGE}:${IMAGE_TAG} nicht ladbar (ghcr.io).\n  Debug: curl -fsSL -H 'Accept: ${ACCEPT}' ${REG_API}/manifests/${IMAGE_TAG}\n  Vorhandene Tags: curl -s '${REG_API}/tags/list'"
fi
if ! jq -e 'type == "object"' "$WORK/index.json" >/dev/null 2>&1; then
    die "Antwort der Registry ist kein JSON-Objekt (Störung oder Rate-Limit?):\n$(head -c 400 "$WORK/index.json")"
fi
# Digest, unter dem der Tag aktuell steht (wie bei 'docker pull' als "Digest" angezeigt)
IMAGE_DIGEST="$(awk 'tolower($1)=="docker-content-digest:" {print $2}' "$WORK/index.hdr" | tr -d '\r' | tail -n 1 || true)"
if [[ -z "$IMAGE_DIGEST" ]]; then
    IMAGE_DIGEST="sha256:$(sha256sum "$WORK/index.json" | awk '{print $1}')"
fi
if jq -e 'has("manifests")' "$WORK/index.json" >/dev/null 2>&1; then
    # Multi-Arch-Index → Manifest passend zur Container-Architektur wählen
    PM_DIGEST="$(jq -r --arg a "$ARCH" '[.manifests[] | select(((.platform.os? // "") == "linux") and ((.platform.architecture? // "") == $a))] | first | .digest // empty' "$WORK/index.json")"
    if [[ -z "$PM_DIGEST" ]]; then
        die "Das Image ${IMAGE}:${IMAGE_TAG} enthält keinen linux/${ARCH}-Build.\n  Plattformen im Index: $(jq -r '[.manifests[].platform.architecture // "?"] | join(", ")' "$WORK/index.json")"
    fi
    if ! reg_curl "$WORK/manifest.json" "${REG_API}/manifests/${PM_DIGEST}" -H "Accept: ${ACCEPT}"; then
        die "Plattform-Manifest (${PM_DIGEST}) für linux/${ARCH} nicht ladbar."
    fi
else
    # Single-Platform-Image ohne Index
    PM_DIGEST="$IMAGE_DIGEST"
    mv "$WORK/index.json" "$WORK/manifest.json"
fi
if ! jq -e '(.layers | type) == "array" and (.layers | length) > 0' "$WORK/manifest.json" >/dev/null 2>&1; then
    die "Das Manifest enthält keine Schichten (layers) – unerwartetes Format:\n$(head -c 400 "$WORK/manifest.json")"
fi

# Upstream-Version + Commit aus den OCI-Labels des Images (best effort)
APP_VERSION="$IMAGE_TAG"
APP_REVISION=""
CONFIG_DIGEST="$(jq -r '.config.digest // empty' "$WORK/manifest.json")"
if [[ -n "$CONFIG_DIGEST" ]] && reg_curl "$WORK/config.json" "${REG_API}/blobs/${CONFIG_DIGEST}"; then
    v="$(jq -r '.config.Labels["org.opencontainers.image.version"] // empty' "$WORK/config.json" 2>/dev/null || true)"
    if [[ -n "$v" ]]; then
        APP_VERSION="$v"
    fi
    APP_REVISION="$(jq -r '.config.Labels["org.opencontainers.image.revision"] // empty' "$WORK/config.json" 2>/dev/null || true)"
fi
echo "    Version: ${APP_VERSION}   Image-Digest: ${IMAGE_DIGEST}"
echo "    Plattform-Manifest (linux/${ARCH}): ${PM_DIGEST}"

OLD_DIGEST="$(cat "$BASE/image.digest" 2>/dev/null | tr -d '[:space:]' || true)"

pull_export() {
    # Lädt ALLE Schichten in Reihenfolge (unterste zuerst), prüft jede gegen ihren
    # SHA256-Digest und entnimmt nur den statischen Export (usr/share/nginx/html).
    local total n=0 dig mt f want got members found=0 note
    local list_args=() x_args=()
    rm -rf "$APP_DIR.new"
    install -d -m 0755 "$APP_DIR.new"
    total="$(jq '.layers | length' "$WORK/manifest.json")"
    echo ">>> Lade ${total} Image-Schichten (jede SHA256-geprüft) und entnehme den statischen Export ..."
    while read -r dig mt; do
        n=$((n + 1))
        case "$mt" in
            *tar+gzip|"") list_args=(-tzf);       x_args=(-xzf) ;;
            *tar+zstd)    list_args=(--zstd -tf); x_args=(--zstd -xf) ;;
            *tar)         list_args=(-tf);        x_args=(-xf) ;;
            *) die "Unbekanntes Schicht-Format '${mt}' in Schicht ${n}/${total}." ;;
        esac
        f="$WORK/layer-${n}.blob"
        if ! reg_curl "$f" "${REG_API}/blobs/${dig}"; then
            die "Schicht ${n}/${total} (${dig}) nicht ladbar.\n  Debug: curl -fL '${REG_API}/blobs/${dig}' -o /tmp/xenkio-blob"
        fi
        want="${dig#sha256:}"
        got="$(sha256sum "$f" | awk '{print $1}')"
        if [[ "$got" != "$want" ]]; then
            die "SHA256 von Schicht ${n}/${total} stimmt NICHT überein!\n  erwartet: ${want}\n  erhalten: ${got}\n  Abbruch – es wird nichts installiert."
        fi
        note=""
        if ! tar "${list_args[@]}" "$f" > "$WORK/members.all"; then
            die "Schicht ${n}/${total} lässt sich nicht lesen (tar-Fehler oben)."
        fi
        # Nur den statischen Export entnehmen; Whiteout-Einträge (.wh.) überspringen.
        # Der Ordner selbst (usr/share/nginx/html) wird nicht gebraucht – alles
        # darunter landet direkt in app.new (--strip-components=4).
        members="$(grep -E '^(\./)?usr/share/nginx/html/.+' "$WORK/members.all" | grep -v '/\.wh\.' || true)"
        if [[ -n "$members" ]]; then
            printf '%s\n' "$members" > "$WORK/members.txt"
            if ! tar "${x_args[@]}" "$f" -C "$APP_DIR.new" --strip-components=4 --no-same-owner --no-same-permissions --no-recursion --files-from "$WORK/members.txt"; then
                die "Schicht ${n}/${total} lässt sich nicht entpacken (tar-Fehler oben)."
            fi
            found=1
            note=" – Export-Anteil entnommen"
        fi
        rm -f "$f"
        echo "    Schicht ${n}/${total}: SHA256 ok${note}"
    done < <(jq -r '.layers[] | "\(.digest) \(.mediaType // "")"' "$WORK/manifest.json")
    if [[ "$found" != "1" ]]; then
        die "Keine Image-Schicht enthält den statischen Export (usr/share/nginx/html) – der Image-Aufbau von Xenkio hat sich geändert. Installer aktualisieren."
    fi
    if [[ ! -s "$APP_DIR.new/index.html" || ! -d "$APP_DIR.new/_next/static" ]]; then
        die "Export unvollständig (index.html oder _next/static fehlen)."
    fi
    if ! grep -qi 'xenkio' "$APP_DIR.new/index.html"; then
        die "index.html enthält nicht 'Xenkio' – unerwarteter Inhalt, Abbruch."
    fi
    chmod -R a+rX "$APP_DIR.new"
    ok "Export entnommen: $(find "$APP_DIR.new/tools" -maxdepth 1 -name '*.html' | wc -l) Tool-Seiten, $(find "$APP_DIR.new" -type f | wc -l) Dateien"
}

if [[ "$OLD_DIGEST" == "$PM_DIGEST" && -s "$APP_DIR/index.html" && -d "$APP_DIR/_next/static" ]]; then
    ok "Statischer Export bereits aktuell (${APP_VERSION}) – Download übersprungen"
else
    pull_export
    echo ">>> Export nach ${APP_DIR} umstellen (Vorversion bleibt als app.prev für den Rollback) ..."
    rm -rf "$BASE/app.prev"
    if [[ -d "$APP_DIR" ]]; then
        mv "$APP_DIR" "$BASE/app.prev"
    fi
    mv "$APP_DIR.new" "$APP_DIR"
fi
printf '%s\n' "$PM_DIGEST" > "$BASE/image.digest"
printf '%s\n' "$IMAGE_DIGEST" > "$BASE/image.index-digest"
printf '%s\n' "$IMAGE_TAG" > "$BASE/image.tag"
printf '%s\n' "$APP_REVISION" > "$BASE/image.revision"
printf 'Xenkio %s\n' "$APP_VERSION" > "$BASE/VERSION"
# Gespeicherte Einstellungen: --update ohne Flags übernimmt Ports und Tag wieder
printf 'PORT=%s\nHTTPS_PORT=%s\nIMAGE_TAG=%s\n' "$PORT" "$HTTPS_PORT" "$IMAGE_TAG" > "$ETC_DIR/install.env"

# ── nginx-Konfiguration ───────────────────────────────────────────────────
# Vorlage (Platzhalter @…@) schreiben, dann per sed füllen. Zeilen mit der
# Markierung '#@tls#' entfallen, wenn HTTPS ausgeschaltet ist.
cat > "$ETC_DIR/nginx.conf.template" <<'NGINXEOF'
# =============================================================================
#  Xenkio – nginx-Konfiguration
#  Erzeugt von Xenkio-Proxmox (install/xenkio.sh). Handarbeit wird beim
#  nächsten --update überschrieben.
#
#  Spiegelt Header und Regeln des offiziellen Docker-Images
#  (docker/nginx.conf in irham3/xenkio). Der nginx-Master läuft NICHT als
#  root (User=xenkio in der systemd-Unit): deshalb keine "user"-Direktive
#  und alle Laufzeit-Pfade unter /run/xenkio bzw. /var/log/xenkio.
# =============================================================================

# user root: nur im Test-Harness gesetzt (XENKIO_ROOT) – dort läuft nginx als
# Namespace-Root und würde sonst die temp-Verzeichnisse chownen (EPERM im NS).
# Im echten Container (kein XENKIO_ROOT) bleibt die Zeile leer: User=xenkio.
@NGINX_USER@
pid @RUN_DIR@/nginx.pid;
error_log @LOG_DIR@/error.log warn;

events {
    worker_connections 1024;
}

http {
    include @NGINX_CONF_DIR@/mime.types;
    default_type application/octet-stream;

    # Kein root, keine Debian-Default-Pfade (/var/lib/nginx): flach unter dem
    # Runtime-Verzeichnis – nginx legt jedes dieser Verzeichnisse selbst an.
    client_body_temp_path @RUN_DIR@/client_body;
    proxy_temp_path        @RUN_DIR@/proxy;
    fastcgi_temp_path      @RUN_DIR@/fastcgi;
    uwsgi_temp_path        @RUN_DIR@/uwsgi;
    scgi_temp_path         @RUN_DIR@/scgi;

    access_log @LOG_DIR@/access.log;

    sendfile on;
    tcp_nopush on;
    keepalive_timeout 65;
    server_tokens off;

    # Mirrors public/_headers and public/_redirects, which only Cloudflare Pages reads.
    map $uri $cache_control {
        ~^/(_next/static|images|fonts|icons)/ "public, max-age=31536000, immutable";
        default                               "public, max-age=3600, stale-while-revalidate=86400";
    }

    # FFmpeg in the video compressor needs SharedArrayBuffer, which needs cross-origin isolation.
    map $uri $coep {
        ~^/tools/video-compressor require-corp;
        default                   "";
    }
    map $uri $coop {
        ~^/tools/video-compressor same-origin;
        default                   "";
    }

    server {
        listen @PORT@;
#@tls# listen @HTTPS_PORT@ ssl;
#@tls# # Lokales Zertifikat der Mini-CA im Container (xenkio-tls-refresh hält es aktuell)
#@tls# ssl_certificate     @TLS_DIR@/server.pem;
#@tls# ssl_certificate_key @TLS_DIR@/server.key;
#@tls# ssl_protocols TLSv1.2 TLSv1.3;
#@tls# ssl_session_cache shared:SSL:10m;
#@tls# ssl_session_timeout 1d;
#@tls# ssl_session_tickets off;

        server_name _;
        root @APP_DIR@;
        absolute_redirect off;

        include @NGINX_CONF_DIR@/mime.types;
        types {
            text/javascript mjs;
        }

        gzip on;
        gzip_types text/css text/plain text/javascript application/javascript application/json application/wasm image/svg+xml;

        add_header X-Frame-Options SAMEORIGIN always;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy strict-origin-when-cross-origin always;
        add_header Permissions-Policy "accelerometer=(), camera=(self), geolocation=(), gyroscope=(), magnetometer=(), microphone=(self), payment=(), usb=()" always;
        add_header Cache-Control $cache_control;
        add_header Cross-Origin-Embedder-Policy $coep;
        add_header Cross-Origin-Opener-Policy $coop;

        location = /tools/og-generator  { return 301 /tools/meta-tag-generator; }
        location = /tools/twitter-card  { return 301 /tools/meta-tag-generator; }

        # CA-Zertifikat zum Importieren auf den Geräten (öffentlich, kein Geheimnis)
#@tls# location = /xenkio-ca.pem {
#@tls#     alias @TLS_DIR@/ca.pem;
#@tls#     default_type application/x-pem-file;
#@tls# }

        # The export writes /tools/merge-pdf.html, so clean URLs resolve to the .html file.
        # A trailing slash would hit the export's per-route folder, which has no index.html.
        location / {
            rewrite ^/(.+)/$ /$1 permanent;
            try_files $uri $uri.html $uri/ =404;
        }

        error_page 404 /404.html;
    }
}
NGINXEOF

tls_note=""
if [[ "$HTTPS_PORT" != "0" ]]; then
    tls_note=" + HTTPS ${HTTPS_PORT}"
fi
# user-Direktive nur im Harness (XENKIO_ROOT gesetzt) – siehe nginx.conf.template
NGINX_USER_LINE=""
if [[ -n "${XENKIO_ROOT:-}" ]]; then
    NGINX_USER_LINE="user root;"
fi
echo ">>> nginx-Konfiguration schreiben (HTTP ${PORT}${tls_note}) ..."
sed -e "s|@APP_DIR@|${APP_DIR}|g" -e "s|@RUN_DIR@|${RUN_DIR}|g" -e "s|@LOG_DIR@|${LOG_DIR}|g" \
    -e "s|@TLS_DIR@|${TLS_DIR}|g" -e "s|@NGINX_CONF_DIR@|${ROOT}/etc/nginx|g" \
    -e "s|@PORT@|${PORT}|g" -e "s|@HTTPS_PORT@|${HTTPS_PORT}|g" \
    -e "s|@NGINX_USER@|${NGINX_USER_LINE}|g" \
    "$ETC_DIR/nginx.conf.template" > "$ETC_DIR/nginx.conf.next"
if [[ "$HTTPS_PORT" == "0" ]]; then
    sed -i '/^#@tls#/d' "$ETC_DIR/nginx.conf.next"
else
    sed -i 's/^#@tls# //' "$ETC_DIR/nginx.conf.next"
fi
# ── TLS: Skript zur Zertifikatsverwaltung, Mini-CA + Server-Zertifikat ────
# Das Skript wird immer installiert; ohne HTTPS-Port tut es nichts.
install -d -m 0755 "${ROOT}/usr/local/sbin"
cat > "$TLS_REFRESH_BIN" <<'TLSEOF'
#!/usr/bin/env bash
# =============================================================================
#  xenkio-tls-refresh – hält das lokale HTTPS-Zertifikat von Xenkio aktuell.
#  Wird von xenkio.service vor jedem Start ausgeführt (ExecStartPre, als
#  Benutzer xenkio) und stellt bei Bedarf neu aus:
#    - CA fehlt oder läuft in weniger als 60 Tagen ab
#        -> neue CA (auf den Geräten neu importieren: /xenkio-ca.pem)
#    - Server-Zertifikat fehlt, passt nicht zu CA/Schlüssel, läuft in weniger
#      als 30 Tagen ab oder eine aktuelle IP-Adresse des Containers fehlt im
#      SAN (DHCP-Wechsel nach einem Reboot)
#        -> neues Server-Zertifikat mit allen aktuellen Namen und IPs
#  Aufruf:  xenkio-tls-refresh            (von systemd, bei jedem Service-Start)
#           xenkio-tls-refresh --show     (Zertifikat anzeigen)
#  Zertifikate: /etc/xenkio/tls/ (gehört xenkio, für den Service beschreibbar)
#
#  OpenSSL-Aufrufe bewusst nur mit uralten, stabilen Optionen (Debian 12 und 13
#  bringen unterschiedliche 3.x-Versionen mit).
# =============================================================================
set -Eeuo pipefail
umask 077

ROOT="${XENKIO_ROOT:-}"
TLS_DIR="${ROOT}/etc/xenkio/tls"
CA_CN="Xenkio Local CA"
SERVER_CN="xenkio"
SERVER_DAYS=825
CA_DAYS=3650

log() { echo "[xenkio-tls] $*"; }

# openssl ohne Fortschritts-Ausgabe; schlägt der Aufruf fehl, landet die
# KOMPLETTE Fehlermeldung auf stdout (und damit im Journal) – nie stumm.
run_quiet() {
    local out="" rc=0
    out="$("$@" 2>&1)" || rc=$?
    if [[ $rc -ne 0 ]]; then
        log "openssl-Aufruf fehlgeschlagen (Exit ${rc}): $*"
        printf '%s\n' "$out"
        return "$rc"
    fi
}

# SAN-Eintrag eines Zertifikats als "DNS:…,DNS:…,IP:…" – portabel über -text
# geparst (Format und Optionsnamen von -ext/-extension unterscheiden sich je
# nach OpenSSL-Version; IPs werden als "IP Address:" ausgegeben).
x509_san() {
    local txt san
    txt="$(openssl x509 -in "$1" -noout -text 2>/dev/null | tr -s ' \n' ' ' || true)"
    san="${txt#*Subject Alternative Name: }"
    san="${san%% X509v3 *}"
    san="${san%% Signature Algorithm:*}"
    san="${san//IP Address:/IP:}"
    san="${san//, /,}"
    printf '%s' "$san"
}

show_cert() {
    if [[ ! -f "$TLS_DIR/server.pem" ]]; then
        echo "[xenkio-tls] kein Server-Zertifikat vorhanden (HTTPS aktiviert?)"
        return 1
    fi
    openssl x509 -in "$TLS_DIR/server.pem" -noout -subject -enddate
    echo "SAN: $(x509_san "$TLS_DIR/server.pem")"
}

case "${1:-}" in
    "") ;;
    --show) show_cert; exit $? ;;
    *) echo "Aufruf: $(basename "$0") [--show]" >&2; exit 2 ;;
esac

# HTTPS nicht aktiviert -> nichts zu tun
if [[ ! -d "$TLS_DIR" ]]; then
    exit 0
fi

ca_valid() {
    if [[ -f "$TLS_DIR/ca.pem" && -f "$TLS_DIR/ca.key" ]]; then
        openssl x509 -in "$TLS_DIR/ca.pem" -noout -checkend $((60 * 86400)) >/dev/null 2>&1
        return $?
    fi
    return 1
}

ensure_ca() {
    if ca_valid; then
        return 0
    fi
    if [[ -f "$TLS_DIR/ca.pem" ]]; then
        log "CA-Zertifikat läuft bald ab – stelle eine NEUE CA aus (auf den Geräten neu importieren: /xenkio-ca.pem)"
    else
        log "Erzeuge lokale Zertifikatsstelle (Mini-CA) für ${SERVER_CN}"
    fi
    run_quiet openssl ecparam -name prime256v1 -genkey -noout -out "$TLS_DIR/ca.key.tmp"
    run_quiet openssl req -x509 -new -sha256 -days "$CA_DAYS" -key "$TLS_DIR/ca.key.tmp" \
        -subj "/CN=${CA_CN}" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -out "$TLS_DIR/ca.pem.tmp"
    mv -f "$TLS_DIR/ca.key.tmp" "$TLS_DIR/ca.key"
    mv -f "$TLS_DIR/ca.pem.tmp" "$TLS_DIR/ca.pem"
    rm -f "$TLS_DIR/ca.srl"
}

# Aktuelle Adressen des Containers: XENKIO_IPS überschreibt (Test-Harness),
# sonst alle IPs von `hostname -I`; Loopback gehört immer dazu.
current_ips() {
    local ips=() ip
    if [[ -n "${XENKIO_IPS:-}" ]]; then
        read -r -a ips <<< "$XENKIO_IPS"
    else
        read -r -a ips <<< "$(hostname -I 2>/dev/null || true)"
    fi
    for ip in "${ips[@]}"; do
        if [[ -n "$ip" ]]; then
            printf '%s\n' "$ip"
        fi
    done
    printf '127.0.0.1\n'
}

build_san() {
    # "DNS:…,DNS:…,IP:…" – DNS-Namen decken den Hostnamen ab, IPs decken den
    # Direktaufruf und einen DHCP-Wechsel ab.
    local san="" hn ip
    hn="$(hostname 2>/dev/null || echo "$SERVER_CN")"
    hn="${hn,,}"
    if ! [[ "$hn" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
        hn="$SERVER_CN"
    fi
    if [[ "$hn" == "$SERVER_CN" ]]; then
        san="DNS:localhost,DNS:${SERVER_CN},DNS:${SERVER_CN}.lan,DNS:${SERVER_CN}.home.arpa"
    else
        san="DNS:localhost,DNS:${SERVER_CN},DNS:${hn},DNS:${hn}.lan,DNS:${SERVER_CN}.lan,DNS:${SERVER_CN}.home.arpa"
    fi
    while read -r ip; do
        san="${san},IP:${ip}"
    done < <(current_ips)
    printf '%s' "$san"
}

server_valid() {
    local ip san key_pub="" cert_pub=""
    if [[ ! -f "$TLS_DIR/server.pem" || ! -f "$TLS_DIR/server.key" ]]; then
        return 1
    fi
    if ! openssl x509 -in "$TLS_DIR/server.pem" -noout -checkend $((30 * 86400)) >/dev/null 2>&1; then
        return 1   # läuft in weniger als 30 Tagen ab oder nicht lesbar
    fi
    if ! openssl verify -CAfile "$TLS_DIR/ca.pem" "$TLS_DIR/server.pem" >/dev/null 2>&1; then
        return 1   # stammt nicht (mehr) von der aktuellen CA
    fi
    key_pub="$(openssl pkey -in "$TLS_DIR/server.key" -pubout 2>/dev/null || true)"
    cert_pub="$(openssl x509 -in "$TLS_DIR/server.pem" -pubkey -noout 2>/dev/null || true)"
    if [[ -z "$key_pub" || "$key_pub" != "$cert_pub" ]]; then
        return 1   # Schlüssel und Zertifikat passen nicht zusammen
    fi
    san="$(x509_san "$TLS_DIR/server.pem")"
    if [[ -z "$san" ]]; then
        return 1   # Zertifikat ohne SAN ist für Browser wertlos
    fi
    while read -r ip; do
        if [[ ",${san}," != *",IP:${ip},"* ]]; then
            return 1   # IP (z. B. nach DHCP-Wechsel) fehlt im Zertifikat
        fi
    done < <(current_ips)
    return 0
}

issue_server() {
    local san
    san="$(build_san)"
    log "Stelle Server-Zertifikat aus für: ${san}"
    run_quiet openssl ecparam -name prime256v1 -genkey -noout -out "$TLS_DIR/server.key.tmp"
    printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n' "$san" > "$TLS_DIR/server.ext.tmp"
    run_quiet openssl req -new -sha256 -key "$TLS_DIR/server.key.tmp" -subj "/CN=${SERVER_CN}" -out "$TLS_DIR/server.csr.tmp"
    run_quiet openssl x509 -req -sha256 -days "$SERVER_DAYS" -in "$TLS_DIR/server.csr.tmp" \
        -CA "$TLS_DIR/ca.pem" -CAkey "$TLS_DIR/ca.key" -CAcreateserial \
        -extfile "$TLS_DIR/server.ext.tmp" -out "$TLS_DIR/server.pem.tmp"
    mv -f "$TLS_DIR/server.key.tmp" "$TLS_DIR/server.key"
    mv -f "$TLS_DIR/server.pem.tmp" "$TLS_DIR/server.pem"
    rm -f "$TLS_DIR/server.csr.tmp" "$TLS_DIR/server.ext.tmp"
}

ensure_ca
if server_valid; then
    log "Server-Zertifikat ist aktuell"
else
    issue_server
fi
chmod 0644 "$TLS_DIR/ca.pem" "$TLS_DIR/server.pem"
chmod 0600 "$TLS_DIR/ca.key" "$TLS_DIR/server.key"
exit 0
TLSEOF
chmod 0755 "$TLS_REFRESH_BIN"

if [[ "$HTTPS_PORT" != "0" ]]; then
    echo ">>> Lokales HTTPS-Zertifikat (Mini-CA) einrichten ..."
    # Der Ordner gehört dem Service-Benutzer – das Skript läuft später vor jedem
    # Service-Start genau so (ExecStartPre).
    if ! as_app_user "$TLS_REFRESH_BIN"; then
        die "TLS-Zertifikat konnte nicht erzeugt werden (openssl-Fehler oben)."
    fi
    "$TLS_REFRESH_BIN" --show | sed 's/^/    /'
    ok "HTTPS-Zertifikat bereit (Mini-CA: ${TLS_DIR}/ca.pem)"
fi

# Konfigurationstest als Service-Benutzer: Rechte-/Syntaxfehler fallen hier auf,
# BEVOR die laufende Konfiguration ersetzt wird. Das Zertifikat muss dafür schon
# existieren – deshalb läuft der TLS-Block oben.
if ! as_app_user "$NGINX_BIN" -t -c "$ETC_DIR/nginx.conf.next"; then
    die "Die nginx-Konfiguration ist ungültig (Fehlermeldung oben) – die laufende Konfiguration wurde nicht geändert."
fi
mv -f "$ETC_DIR/nginx.conf.next" "$ETC_DIR/nginx.conf"
ok "nginx-Konfiguration ok (Port ${PORT}, bindet 0.0.0.0)"

# ── systemd-Unit ──────────────────────────────────────────────────────────
# Zeilen mit '#@tls#' entfallen, wenn HTTPS ausgeschaltet ist.
install -d -m 0755 "${ROOT}/etc/systemd/system"
cat > "$UNIT_FILE.next" <<'UNITEOF'
[Unit]
Description=Xenkio - 130+ browser tools for PDFs, images, video, text and code
Documentation=https://github.com/HatchetMan111/xenkio-server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=@APP_USER@
Group=@APP_USER@
# Vor jedem Start: (1) Zertifikat auf die aktuelle Container-IP prüfen,
# (2) nginx-Konfiguration testen – ein Fehler landet sichtbar im Journal.
#@tls# ExecStartPre=@TLS_REFRESH@
ExecStartPre=@NGINX_BIN@ -t -c @CONF@
ExecStart=@NGINX_BIN@ -c @CONF@ -g "daemon off;"
ExecReload=@NGINX_BIN@ -c @CONF@ -s reload
Restart=always
RestartSec=3
KillSignal=SIGQUIT
TimeoutStopSec=20

# Läuft ohne root und ohne Capabilities; schreibbar sind nur Log- und
# Runtime-Ordner (und bei HTTPS der Zertifikat-Ordner).
NoNewPrivileges=yes
CapabilityBoundingSet=
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=yes
ReadWritePaths=@LOG_DIR@
#@tls# ReadWritePaths=@TLS_DIR@
RuntimeDirectory=@APP_USER@

[Install]
WantedBy=multi-user.target
UNITEOF
sed -e "s|@APP_USER@|${APP_USER}|g" -e "s|@NGINX_BIN@|${NGINX_BIN}|g" -e "s|@CONF@|${ETC_DIR}/nginx.conf|g" \
    -e "s|@TLS_REFRESH@|${TLS_REFRESH_BIN}|g" -e "s|@LOG_DIR@|${LOG_DIR}|g" -e "s|@TLS_DIR@|${TLS_DIR}|g" \
    "$UNIT_FILE.next" > "$UNIT_FILE.next2"
if [[ "$HTTPS_PORT" == "0" ]]; then
    sed -i '/^#@tls#/d' "$UNIT_FILE.next2"
else
    sed -i 's/^#@tls# //' "$UNIT_FILE.next2"
fi
mv -f "$UNIT_FILE.next2" "$UNIT_FILE"
rm -f "$UNIT_FILE.next"
chmod 0644 "$UNIT_FILE"
ok "systemd-Unit geschrieben: ${UNIT_FILE}"

# Log-Rotation für Zugriffs-/Fehlerlog (soll nicht unbegrenzt wachsen)
if [[ -d "${ROOT}/etc/logrotate.d" ]]; then
    cat > "${ROOT}/etc/logrotate.d/${APP_NAME}" <<ROTATEEOF
${LOG_DIR}/*.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    sharedscripts
    postrotate
        systemctl kill -s SIGUSR1 --kill-who=main ${APP_NAME}.service >/dev/null 2>&1 || true
    endscript
}
ROTATEEOF
fi

echo ">>> Starte ${APP_NAME}.service ..."
systemctl daemon-reload
# Debians Default-Unit (Port 80, "Welcome to nginx") wird nicht gebraucht – Xenkio
# bringt seine eigene nginx-Unit mit. Sie wird gestoppt und gemaskt, damit ein
# späteres Paket-Upgrade sie nicht wieder startet.
systemctl disable --now nginx.service >/dev/null 2>&1 || true
systemctl mask nginx.service >/dev/null 2>&1 || true
if ! systemctl enable "$APP_NAME" >/dev/null 2>&1; then
    die "systemd-Unit ${APP_NAME} konnte nicht aktiviert werden (prüfen: journalctl -u ${APP_NAME})."
fi
if ! systemctl restart "$APP_NAME"; then
    journalctl -u "$APP_NAME" --no-pager -n 30 2>/dev/null || true
    die "${APP_NAME}.service startet nicht – Logs oben (Details: systemctl status ${APP_NAME} -l)."
fi

echo ">>> Warten, bis Xenkio auf Port ${PORT} antwortet ..."
code=""
for _ in $(seq 1 30); do
    code="$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://127.0.0.1:${PORT}/" || true)"
    if [[ "$code" == "200" ]]; then
        break
    fi
    sleep 1
done
if [[ "$code" != "200" ]]; then
    journalctl -u "$APP_NAME" --no-pager -n 30 2>/dev/null || true
    tail -n 15 "${LOG_DIR}/error.log" 2>/dev/null || true
    die "Xenkio antwortet nicht auf http://127.0.0.1:${PORT}/ (letzter HTTP-Code: ${code:-000})."
fi
ok "HTTP ok: http://127.0.0.1:${PORT}/ (HTTP 200)"

if [[ "$HTTPS_PORT" != "0" ]]; then
    tcode=""
    for _ in $(seq 1 10); do
        tcode="$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' --cacert "${TLS_DIR}/ca.pem" "https://127.0.0.1:${HTTPS_PORT}/" || true)"
        if [[ "$tcode" == "200" ]]; then
            break
        fi
        sleep 1
    done
    if [[ "$tcode" != "200" ]]; then
        journalctl -u "$APP_NAME" --no-pager -n 30 2>/dev/null || true
        die "HTTPS antwortet nicht korrekt auf https://127.0.0.1:${HTTPS_PORT}/ (HTTP-Code ${tcode:-000}).\n  Zertifikat prüfen: openssl x509 -in ${TLS_DIR}/server.pem -noout -text"
    fi
    ok "HTTPS ok: https://127.0.0.1:${HTTPS_PORT}/ (HTTP 200, Zertifikat der lokalen CA akzeptiert)"
fi

echo ">>> Setup abgeschlossen – Xenkio ${APP_VERSION} läuft als ${APP_NAME}.service"
INNEREOF
}

run_inner_setup() {
    local ct_id="$1" host_dns=""
    header "⚙️  Installiere Xenkio im Container ${ct_id}"
    # DNS des Hosts in den Container bringen (dort resolvert das Setup garantiert –
    # der DHCP-DNS des Zielnetzes war bei früheren Installationen unzuverlässig).
    host_dns="$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
                | awk '{print $2}' | grep -v '^127\.' | head -n 1 || true)"
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" "/root/setup-inner.sh"
    # Variablen via env in den Container (kein Expansion-Heredoc → keine
    # Escaping-Gruben). set -o pipefail: ein Crash im Inner-Script darf nicht
    # durch `tee` maskiert werden (sonst meldet der Host Erfolg, der CT nicht).
    # XENKIO_NO_SETPRIV=1 setzt der Test-Harness (setpriv kann im User-Namespace
    # nicht auf eine andere UID wechseln) – im echten Container bleibt er unset.
    pct exec "$ct_id" -- env \
        APP_NAME="$APP_NAME" APP_USER="$APP_USER" \
        PORT="$PORT" HTTPS_PORT="$HTTPS_PORT" \
        HOST_DNS="${host_dns}" IMAGE="$IMAGE" IMAGE_TAG="$IMAGE_TAG" \
        INSTALLER_VERSION="$INSTALLER_VERSION" \
        XENKIO_NO_SETPRIV="${XENKIO_NO_SETPRIV:-0}" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/xenkio-setup.log'
    pct exec "$ct_id" -- rm -f /root/setup-inner.sh
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code="" state="" body="" asset="" ctype="" tcode=""
    local ct_ip="" host_code=""

    header "✅ Verifikation"

    # 1) Service aktiv?
    tries=0
    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet "$APP_NAME" 2>/dev/null; then
            ok "Service ${APP_NAME} läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service ${APP_NAME} läuft nicht.\n\n$(collect_ct_diag "$ct_id")"
        fi
        sleep 1
    done

    # 2) Service enabled? (Reboot-Sicherheit)
    if pct exec "$ct_id" -- systemctl is-enabled --quiet "$APP_NAME" 2>/dev/null; then
        ok "Service ist enabled (startet beim Booten des Containers automatisch)"
    else
        die "Service ${APP_NAME} ist nicht enabled – nach einem Container-Reboot startet Xenkio nicht.\n  Fix: pct exec ${ct_id} -- systemctl enable ${APP_NAME}"
    fi

    # 3) Web-UI antwortet im Container? (Grube: curl -w gibt bei Verbindungsfehler
    #    bereits 000 aus – NIE zusätzlich || echo 000 anhängen, sonst falsch-positiv.)
    tries=0
    while true; do
        code="$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 5 -w '%{http_code}' \
                "http://127.0.0.1:${PORT}/" 2>/dev/null || true)"
        if [[ "$code" == "200" ]]; then
            ok "Web-UI antwortet (HTTP 200 auf http://127.0.0.1:${PORT}/)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-000}).\n\n$(collect_ct_diag "$ct_id")"
        fi
        sleep 1
    done

    # 4) Inhalt prüfen: Es muss Xenkio sein (nicht Debians "Welcome to nginx") …
    body="$(pct exec "$ct_id" -- curl -s --max-time 10 "http://127.0.0.1:${PORT}/" 2>/dev/null || true)"
    # Herestring statt Pipe: bei großem index.html (echtes Upstream-Image,
    # >64 KB) würde `grep -q` früh schließen, `printf` SIGPIPE bekommen und
    # unter `set -o pipefail` fälschlich als Fehler gelten.
    if grep -qi 'xenkio' <<< "$body"; then
        ok "Inhalt: Startseite ist Xenkio ('Xenkio' im HTML gefunden)"
    else
        die "Die Startseite enthält nicht 'Xenkio' – falscher Inhalt (Default-Seite?) oder leere Antwort.\n\n$(collect_ct_diag "$ct_id")"
    fi
    #    … und ein JS-Asset der Startseite muss mit dem richtigen Content-Type ausgeliefert werden.
    asset="$(printf '%s' "$body" | grep -oE '/_next/static/[^" <>]+\.js' | head -n 1 || true)"
    if [[ -z "$asset" ]]; then
        die "In der Startseite wurde kein JS-Asset (/_next/static/…js) gefunden – unerwarteter Export-Aufbau."
    fi
    ctype="$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 10 -w '%{http_code} %{content_type}' \
            "http://127.0.0.1:${PORT}${asset}" 2>/dev/null || true)"
    if [[ "$ctype" == 200\ *javascript* ]]; then
        ok "Asset ${asset} → ${ctype}"
    else
        die "JS-Asset wird falsch ausgeliefert: ${asset} → '${ctype:-keine Antwort}' (erwartet: 200 … javascript).\n\n$(collect_ct_diag "$ct_id")"
    fi

    # 5) Tool-Seite (clean URL → .html): nur Warnung, falls Upstream den Slug mal umbenennt
    code="$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 10 -w '%{http_code}' \
            "http://127.0.0.1:${PORT}/tools/merge-pdf" 2>/dev/null || true)"
    if [[ "$code" == "200" ]]; then
        ok "Tool-Seite /tools/merge-pdf → HTTP 200 (clean URLs lösen auf .html auf)"
    else
        warn "Tool-Seite /tools/merge-pdf → HTTP ${code:-000} (Slug geändert oder nginx-Regel defekt)"
    fi

    # 6) HTTPS: Zertifikat der lokalen CA muss für 127.0.0.1 gültig sein
    if [[ "$HTTPS_PORT" != "0" ]]; then
        tcode="$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 10 -w '%{http_code}' \
                 --cacert "/etc/${APP_NAME}/tls/ca.pem" "https://127.0.0.1:${HTTPS_PORT}/" 2>/dev/null || true)"
        if [[ "$tcode" == "200" ]]; then
            ok "HTTPS ok: Zertifikat der lokalen CA ist gültig (https://127.0.0.1:${HTTPS_PORT}/ → 200)"
        else
            die "HTTPS-Aufruf mit der lokalen CA fehlgeschlagen (HTTP-Code ${tcode:-000}).\n  Debug: pct exec ${ct_id} -- openssl x509 -in /etc/${APP_NAME}/tls/server.pem -noout -text"
        fi
    fi

    # 7) Erreichbarkeit vom PROXMOX-HOST aus (die Nutzer-URL läuft über die CT-IP;
    #    im CT-Loopback kann alles OK sein, während eine Firewall draußen blockt).
    ct_ip="$(get_ct_ip "$ct_id")"
    if [[ -n "$ct_ip" ]]; then
        host_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://${ct_ip}:${PORT}/" || true)"
        if [[ "$host_code" == "200" ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${PORT} (HTTP 200)"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${PORT})."
            info "Prüfen: CT-Firewall (pct config ${ct_id} | grep -E 'net0|firewall') und Bridge-Setup."
        fi
        if [[ "$HTTPS_PORT" != "0" ]]; then
            host_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 "https://${ct_ip}:${HTTPS_PORT}/" || true)"
            if [[ "$host_code" == "200" ]]; then
                ok "Vom Host erreichbar: https://${ct_ip}:${HTTPS_PORT} (HTTP 200, lokale CA)"
            else
                warn "HTTPS vom Host nicht erreichbar (HTTP ${host_code:-000} über https://${ct_ip}:${HTTPS_PORT})."
            fi
        fi
    fi

    # 8) Autostart (Reboot-Sicherheit)
    state="$(pct config "$ct_id" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2}' | tr -d ' ' || true)"
    if [[ "$state" == "1" ]]; then
        ok "Autostart: onboot=1 (Container startet nach Host-Reboot automatisch)"
    else
        die "onboot=1 fehlt in der CT-Config – nach einem Host-Reboot startet der Container nicht.\n  Fix: pct set ${ct_id} --onboot 1"
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    local ct_ip ver tools mac
    header "🧰  Xenkio ist bereit!"

    ct_ip="$(get_ct_ip "$CT_ID")"
    ct_ip="${ct_ip:-<IP-ADRESSE>}"
    ver="$(get_installed_version "$CT_ID")"
    tools="$(pct exec "$CT_ID" -- sh -c "ls /opt/${APP_NAME}/app/tools/*.html 2>/dev/null | wc -l" 2>/dev/null | tr -d '[:space:]' || true)"
    mac="$(get_ct_mac "$CT_ID")"

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 HTTP:      http://${ct_ip}:${PORT}${NC}"
    if [[ "$HTTPS_PORT" != "0" ]]; then
        echo -e "  ${GREEN}  🔒 HTTPS:     https://${ct_ip}:${HTTPS_PORT}${NC}"
    fi
    echo -e "  ${GREEN}  🧾 Tools:     ${tools:-?} Browser-Tools – kein Konto, keine Uploads${NC}"
    if [[ -n "$ver" ]]; then
        echo -e "  ${GREEN}  📦 Version:   ${ver}${NC}"
    fi
    echo -e "  ${GREEN}  🆔 Container: ${CT_ID} (${CT_HOSTNAME})   Terminal: pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    if [[ -n "$mac" ]]; then
        echo -e "  ${GREEN}  🔩 MAC:       ${mac}   (für die DHCP-Reservierung im Router)${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer: v${INSTALLER_VERSION}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    if [[ "$HTTPS_PORT" != "0" ]]; then
        echo -e "  ${CYAN}Für ALLE Funktionen die HTTPS-URL nutzen:${NC}"
        echo "  - Kopieren, Kamera und Mikrofon funktionieren nur über HTTPS"
        echo "    (http:// im LAN ist für den Browser kein sicherer Kontext)."
        echo "  - Beim ersten Aufruf die Zertifikatwarnung bestätigen (lokale CA)."
        echo "  - Ohne Warnung (und für PWA/Offline): CA-Zertifikat auf den Geräten importieren:"
        echo "      Download:  http://${ct_ip}:${PORT}/xenkio-ca.pem   (Anleitung im README)"
        echo ""
    fi
    echo -e "  ${CYAN}Gut zu wissen:${NC}"
    echo "  - Die Tools verarbeiten Dateien im Browser. Einige laden Modelle/Code beim"
    echo "    ersten Einsatz aus dem Internet (Video-Kompressor, PDF→Word, Hintergrund-"
    echo "    Entferner, Sprache→Text); die eigenen Dateien bleiben dabei immer lokal."
    echo "  - Ein paar Tools fragen bewusst externe Dienste (DNS-Lookup, My IP, Link-Kürzer, Speedtest)."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:      ${ONE_LINER} --status"
    echo "  Update:      ${ONE_LINER} --update"
    echo "  Reboot-Test: ${ONE_LINER} --reboot-test"
    echo "  Deinstall:   ${ONE_LINER} --uninstall"
    echo "  Logs:        pct exec ${CT_ID} -- journalctl -u ${APP_NAME} -f"
    echo "  Rollback:    pct exec ${CT_ID} -- systemctl stop ${APP_NAME}"
    echo "               pct exec ${CT_ID} -- bash -c 'rm -rf /opt/${APP_NAME}/app && mv /opt/${APP_NAME}/app.prev /opt/${APP_NAME}/app'"
    echo "               pct exec ${CT_ID} -- systemctl start ${APP_NAME}"
    echo ""
    warn "Port ${PORT} nicht im Router freigeben – Xenkio ist für das Heim-/Firmennetz gedacht."
}

show_service_status() {
    local ct_id="$1" ver=""
    if pct exec "$ct_id" -- systemctl is-active --quiet "$APP_NAME" 2>/dev/null; then
        ok "Service:   ${APP_NAME} läuft"
    else
        err "Service:   ${APP_NAME} läuft NICHT"
        info "Logs:      pct exec ${ct_id} -- journalctl -u ${APP_NAME} -e"
    fi
    ver="$(get_installed_version "$ct_id")"
    if [[ -n "$ver" ]]; then
        info "Version:   ${ver}"
    else
        warn "Version:   nicht ermittelbar (App installiert?)"
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🧰 Installiere Xenkio (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    local need
    for need in pct pvesm pveam; do
        command -v "$need" >/dev/null 2>&1 || die "${need} nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    done

    # Bereits vorhanden? (explizite --id oder Hostname)
    local existing="" other=""
    if [[ -n "$CT_ID" ]] && pct status "$CT_ID" &>/dev/null; then
        other="$(pct config "$CT_ID" 2>/dev/null | awk -F': ' '/^hostname:/ {print $2}' || true)"
        if [[ "$other" != "$CT_HOSTNAME" ]]; then
            die "CT ${CT_ID} gehört zu '${other:-?}' und wird nicht angefasst.\n  Anderen --id wählen oder den Hostname per --hostname anpassen."
        fi
        existing="$CT_ID"
    fi
    if [[ -z "$existing" && -z "$CT_ID" ]]; then
        existing="$(find_ct_id_by_hostname || true)"
    fi
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container ${existing} (${CT_HOSTNAME}) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container ${existing} mit Hostname '${CT_HOSTNAME}' existiert bereits.\n  Update:        ${ONE_LINER} --update\n  Neu aufsetzen: ${ONE_LINER} --force"
        fi
    fi

    prepare_template
    select_storage
    if [[ -z "$CT_ID" ]]; then
        CT_ID="$(find_free_id)"
        info "Nächste freie CT-ID: ${CT_ID}"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD="$(openssl rand -base64 12 2>/dev/null || true)"
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="xk-$(date +%s)"
        fi
    fi

    # SSH-Key (optional) auflösen: Datei oder URL
    local ssh_keys_args=() net0=""
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            wget -q --tries=3 -O "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP},firewall=0"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi

    header "🚀 Erzeuge Container ${CT_ID} (${CT_HOSTNAME})"
    info "Ressourcen: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_SWAP} MB Swap, ${CT_ROOTFS} GB Disk auf ${CT_STORAGE}"
    # Unprivilegiert und OHNE nesting/keyctl (braucht nginx nicht) – weniger Angriffsfläche.
    pct create "$CT_ID" "${TEMPLATE_STORAGE}:vztmpl/${CT_TEMPLATE}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --onboot 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"
    ok "Container ${CT_ID} erstellt"

    if ! pct start "$CT_ID" 2>&1 | tail -n 3; then
        die "pct start ${CT_ID} fehlgeschlagen (Ausgabe oben).\n  Manuell: pct start ${CT_ID} && pct status ${CT_ID}"
    fi
    verify_ct_started "$CT_ID"
    wait_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Xenkio (neuester Image-Stand)"
    local ct_id remote="" installed=""
    ct_id="$(find_ct_id_by_hostname || true)"
    if [[ -z "$ct_id" ]]; then
        if [[ -n "$CT_ID" ]]; then
            die "Kein Container mit der ID ${CT_ID} vorhanden."
        fi
        die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden.\n  Erst installieren:  ${ONE_LINER}\n  Oder die ID direkt angeben:  ${ONE_LINER} --update --id <CT-ID>"
    fi
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id"
    read_stored_settings "$ct_id"
    validate_settings
    verify_ct_dns "$ct_id"

    installed="$(pct exec "$ct_id" -- cat "/opt/${APP_NAME}/image.index-digest" 2>/dev/null | tr -d '[:space:]' || true)"
    remote="$(remote_image_digest "$IMAGE_TAG")"
    if [[ -n "$installed" && -n "$remote" ]]; then
        if [[ "$installed" == "$remote" ]]; then
            info "Image-Stand: installiert ${installed:0:19} = aktuell ${remote:0:19} (kein neuerer Export – Konfiguration und Service werden geprüft)"
        else
            info "Image-Stand: installiert ${installed:0:19} → aktuell ${remote:0:19} (es wird ein neuerer Export geladen)"
        fi
    fi
    show_service_status "$ct_id"

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"
    ok "Update abgeschlossen – die Vorversion liegt als Rollback in /opt/${APP_NAME}/app.prev"
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Xenkio"

    local ct_id answer=""
    ct_id="$(find_ct_id_by_hostname || true)"
    if [[ -z "$ct_id" ]]; then
        if [[ -n "$CT_ID" ]]; then
            die "Kein Container mit der ID ${CT_ID} vorhanden."
        fi
        warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container ${ct_id} (${CT_HOSTNAME}) wird GESTOPPT und GELÖSCHT."
    warn "Xenkio speichert keine Nutzerdaten im Container – außer der Installation selbst geht nichts verloren."
    if ! $ASSUME_YES; then
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container ${ct_id} entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Xenkio"
    local ct_id state remote="" installed="" tag="" ip code="" onboot=""
    info "Installer-Version: v${INSTALLER_VERSION}"

    ct_id="$(find_ct_id_by_hostname || true)"
    if [[ -z "$ct_id" ]]; then
        if [[ -n "$CT_ID" ]]; then
            die "Kein Container mit der ID ${CT_ID} vorhanden."
        fi
        warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"
    state="$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)"
    echo "Container:  ${ct_id} (${state:-unbekannt}) – ${CT_HOSTNAME}"
    onboot="$(pct config "$ct_id" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2}' | tr -d ' ' || true)"
    if [[ "$onboot" == "1" ]]; then
        ok "Autostart: onboot=1"
    else
        warn "Autostart: onboot nicht gesetzt (pct set ${ct_id} --onboot 1)"
    fi
    if [[ "$state" != "running" ]]; then
        warn "Container ist gestoppt – Service/Web-UI nicht prüfbar. Starten: pct start ${ct_id}"
        return 0
    fi
    read_stored_settings "$ct_id"
    validate_settings
    show_service_status "$ct_id"

    installed="$(pct exec "$ct_id" -- cat "/opt/${APP_NAME}/image.index-digest" 2>/dev/null | tr -d '[:space:]' || true)"
    tag="$(pct exec "$ct_id" -- cat "/opt/${APP_NAME}/image.tag" 2>/dev/null | tr -d '[:space:]' || true)"
    remote="$(remote_image_digest "${tag:-$IMAGE_TAG}")"
    if [[ -n "$installed" && -n "$remote" && "$installed" != "$remote" ]]; then
        warn "Update verfügbar: Image-Stand ${remote:0:19} ist neuer als der installierte (${installed:0:19})"
        info "Update:     ${ONE_LINER} --update"
    elif [[ -n "$installed" && -n "$remote" ]]; then
        ok "Image-Stand aktuell (${installed:0:19}, Tag ${tag:-$IMAGE_TAG})"
    else
        info "Remote-Stand nicht ermittelbar (ghcr.io nicht erreichbar oder curl/jq fehlen auf dem Host)"
    fi

    ip="$(get_ct_ip "$ct_id")"
    if [[ -n "$ip" ]]; then
        code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://${ip}:${PORT}/" || true)"
        if [[ "$code" == "200" ]]; then
            ok "Web-UI:    http://${ip}:${PORT}  (HTTP 200)"
        else
            warn "Web-UI:    HTTP-Code ${code:-unbekannt} von http://${ip}:${PORT}"
        fi
        if [[ "$HTTPS_PORT" != "0" ]]; then
            code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 "https://${ip}:${HTTPS_PORT}/" || true)"
            if [[ "$code" == "200" ]]; then
                ok "HTTPS-UI:  https://${ip}:${HTTPS_PORT}  (HTTP 200)"
            else
                warn "HTTPS-UI:  HTTP-Code ${code:-unbekannt} von https://${ip}:${HTTPS_PORT}"
            fi
        fi
    fi
}

# ── Reboot-Test ────────────────────────────────────────────────────────────
# Führt den geforderten Testdurchlauf aus: Installation → Reboot → Web-UI
# wieder erreichbar, mit Logausgabe als Beleg.
do_reboot_test() {
    header "🔁 Reboot-Test: Container neu starten und Autostart beweisen"
    local ct_id ip url boot_before boot_after t0 state code tries onboot
    ct_id="$(find_ct_id_by_hostname || true)"
    if [[ -z "$ct_id" ]]; then
        if [[ -n "$CT_ID" ]]; then
            die "Kein Container mit der ID ${CT_ID} vorhanden."
        fi
        die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id"
    read_stored_settings "$ct_id"
    validate_settings
    ip="$(get_ct_ip "$ct_id")"
    if [[ -z "$ip" ]]; then
        die "Container ${ct_id} hat keine IP-Adresse – Web-UI nicht adressierbar."
    fi
    url="http://${ip}:${PORT}/"
    boot_before="$(pct exec "$ct_id" -- cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '[:space:]' || true)"
    info "Vorher:   Web-UI ${url} → HTTP $(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" || true)"
    info "Starte Neustart: pct reboot ${ct_id} ..."
    t0=$(date +%s)
    pct reboot "$ct_id" || die "pct reboot ${ct_id} fehlgeschlagen (Ausgabe oben)."

    tries=0
    while true; do
        state="$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)"
        if [[ "$state" == "running" ]]; then
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            die "Container ${ct_id} läuft nach dem Neustart nicht (Status: ${state:-unbekannt}).\n  Prüfen: pct status ${ct_id} && pct start ${ct_id}"
        fi
        sleep 2
    done
    ok "Container läuft wieder (nach $(( $(date +%s) - t0 )) s)"

    # Web-UI vom HOST aus anpollen – genau der Weg, den der Nutzer geht.
    tries=0
    while true; do
        code="$(curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$url" || true)"
        if [[ "$code" == "200" ]]; then
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 90 ]]; then
            die "Web-UI antwortet nach dem Reboot nicht (HTTP ${code:-000}) nach $(( $(date +%s) - t0 )) s.\n\n$(collect_ct_diag "$ct_id")"
        fi
        sleep 2
    done
    ok "Web-UI antwortet wieder: HTTP 200 von ${url} – nach $(( $(date +%s) - t0 )) s"

    boot_after="$(pct exec "$ct_id" -- cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "$boot_before" && -n "$boot_after" && "$boot_before" != "$boot_after" ]]; then
        ok "Boot-ID hat sich geändert – der Container hat tatsächlich neu gestartet"
    else
        warn "Boot-ID unverändert oder nicht lesbar – der Neustart ist so nicht belegt"
    fi
    if pct exec "$ct_id" -- systemctl is-active --quiet "$APP_NAME" 2>/dev/null; then
        ok "Service ${APP_NAME} läuft nach dem Reboot (systemd-Autostart)"
    else
        die "Service ${APP_NAME} läuft nach dem Reboot NICHT.\n\n$(collect_ct_diag "$ct_id")"
    fi
    if pct exec "$ct_id" -- systemctl is-enabled --quiet "$APP_NAME" 2>/dev/null; then
        ok "Service ist enabled"
    else
        die "Service ist nach dem Reboot nicht enabled.\n\n$(collect_ct_diag "$ct_id")"
    fi
    onboot="$(pct config "$ct_id" 2>/dev/null | awk -F': ' '/^onboot:/ {print $2}' | tr -d ' ' || true)"
    if [[ "$onboot" == "1" ]]; then
        ok "Autostart: onboot=1 (Container startet auch nach einem Host-Reboot)"
    else
        warn "Autostart: onboot nicht gesetzt (pct set ${ct_id} --onboot 1)"
    fi
    echo ""
    echo "Service-Journal seit dem Neustart (journalctl -u ${APP_NAME} -b) – Beleg für den Autostart:"
    pct exec "$ct_id" -- journalctl -u "$APP_NAME" -b --no-pager 2>/dev/null | tail -n 12 | sed 's/^/    /' || true
    echo ""
    header "✔ REBOOT-TEST BESTANDEN – Web-UI nach $(( $(date +%s) - t0 )) s wieder erreichbar"
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR="$(mktemp -d)"

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
elif $REBOOT_TEST; then
    do_reboot_test
else
    do_install
fi
