#!/usr/bin/env bash
# =============================================================================
#  🧪 Xenkio-Proxmox – Mock-Binaries für den Harness
#  Wird von harness/run.sh gesourct: write_mocks legt alle Mocks in $HMK ab.
#
#  Konventionen aller Mocks:
#    - Aufrufe werden nach $HARNESS_STATE/calls.log protokolliert ("[pct] …")
#    - Hebel-Dateien in $HARNESS_STATE schalten Fehlerszenarien frei
#    - das "Container-Dateisystem" liegt unter $HARNESS_ROOT (Pfad-Präfix)
#    - HARNESS_ROLE=host|inner unterscheidet Host-Script und Container-Setup
#    - HARNESS_SETPRIV=0: keine Benutzer-Trennung (kein UID-Bereichts-Mapping
#      verfügbar) – der Service läuft im Harness dann als Namespace-Root
#
#  Besonderheit: der systemctl-Mock interpretiert ExecStartPre/ExecStart der
#  geschriebenen Unit WIRKLICH und startet so den echten nginx. Alle curl-Aufrufe
#  gegen 127.0.0.1/localhost gehen an das echte curl durch – der Harness prüft
#  also gegen einen laufenden nginx, nicht gegen eine Antwort-Kulisse.
# =============================================================================
write_mocks() {
    # echten nginx-Pfad übernehmen (vom Runner gesetzt) oder selbst suchen
    if [[ -z "${NGINX_REAL:-}" ]]; then
        NGINX_REAL="$(env -i bash -c 'PATH=/usr/local/sbin:/usr/sbin:/sbin:/usr/bin:/bin command -v nginx' 2>/dev/null || true)"
    fi
    echo "$NGINX_REAL" > "$HMK/nginx_real"
    cat > "$HMK/lib.sh" <<'MOCKEOF'
# gemeinsame Helfer für alle Mocks (wird von jedem Mock gesourct)
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
HMK="$(dirname "$HS")"
HROOT="${HARNESS_ROOT:?HARNESS_ROOT fehlt}"
ST="$HMK/static"                     # statische Harness-Dateien (überlebt reset_state)
INNERBIN="$(cat "$ST/innerbin" 2>/dev/null)"
SETPRIV="${HARNESS_SETPRIV:-1}"
log() { echo "[$(basename "$0")] $*" >> "$HS/calls.log"; }
lever() { [[ -e "$HS/lever_$1" ]]; }
app_uid() { awk -F: '$1=="xenkio" {print $3}' "$HROOT/etc/passwd" 2>/dev/null; }
app_gid() { awk -F: '$1=="xenkio" {print $3}' "$HROOT/etc/group" 2>/dev/null; }
MOCKEOF

    cat > "$HMK/mock-sleep" <<'MOCKEOF'
#!/usr/bin/env bash
exit 0
MOCKEOF

    cat > "$HMK/mock-dpkg" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
if [[ "${1:-}" == "--print-architecture" ]]; then
    if [[ "${HARNESS_ROLE:-host}" == "inner" ]]; then cat "$HS/ct_arch"; else cat "$HS/host_arch"; fi
    exit 0
fi
echo "mock-dpkg: unerwarteter Aufruf: $*" >&2
exit 97
MOCKEOF

    cat > "$HMK/mock-uname" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
case "$(cat "$HS/host_arch" 2>/dev/null)" in
    amd64) echo "x86_64" ;;
    arm64) echo "aarch64" ;;
    *)     echo "unknown" ;;
esac
exit 0
MOCKEOF

    cat > "$HMK/mock-pveam" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
case "$1" in
    list)
        stor="${2:-}"
        echo "NAME                                                          SIZE"
        if [[ -d "$HS/templates/$stor" ]]; then
            for f in "$HS/templates/$stor"/*; do
                if [[ -e "$f" ]]; then
                    printf '%s:vztmpl/%s   120.03MB\n' "$stor" "$(basename "$f")"
                fi
            done
        fi
        exit 0 ;;
    available)
        while read -r n; do
            [[ -n "$n" ]] && echo "system $n"
        done < "$HS/pveam_available"
        exit 0 ;;
    update)
        touch "$HS/pveam_updated"
        exit 0 ;;
    download)
        if lever pveam_download_fail; then
            echo "command 'pveam download $2 $3' failed: unable to download (mock)" >&2
            exit 1
        fi
        mkdir -p "$HS/templates/$2"
        : > "$HS/templates/$2/$3"
        exit 0 ;;
esac
echo "mock-pveam: unerwarteter Aufruf: $*" >&2
exit 97
MOCKEOF

    cat > "$HMK/mock-pvesm" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
echo "Name             Type     Status           Total            Used       Available        %"
if lever pvesm_empty; then
    exit 0
fi
cat "$HS/pvesm"
exit 0
MOCKEOF

    cat > "$HMK/mock-pvesh" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
    if lever nextid_fail; then
        echo "pvesh: connection refused (mock)" >&2
        exit 2
    fi
    # wie das Original: kleinste freie VMID ab 100
    id=100
    while awk '{print $1}' "$HS/ct_list" 2>/dev/null | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
    exit 0
fi
echo "mock-pvesh: unerwarteter Aufruf: $*" >&2
exit 97
MOCKEOF

    cat > "$HMK/mock-pct" <<'MOCKEOF'
#!/usr/bin/env bash
# pct-Mock: Zustand in $HS (ct_list, ct_<id>.status/.config/.create), "Container-
# Dateisystem" unter $HROOT. pct exec führt Befehle lokal mit dem Inner-Fakebin aus
# (nur bei laufendem CT, sonst Exit 255 wie das Original).
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi
exists() { [[ -f "$HS/ct_${1}.status" ]]; }
boot() { HARNESS_ROLE=inner "$INNERBIN/systemctl" boot >/dev/null 2>&1 || true; }
halt() { HARNESS_ROLE=inner "$INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true; }
rw() { # Container-Pfade in EINEM Argument auf das Mock-Root umschreiben
    local a="$1" p
    for p in /opt/xenkio /etc/xenkio /etc/nginx /etc/dhcp /var/log/xenkio /usr/sbin/nginx /usr/local/sbin /etc/systemd /root /etc/passwd /etc/group /etc/resolv.conf /var/log/xenkio-setup.log; do
        if [[ "$a" == "$p" || "$a" == "$p"/* ]]; then a="$HROOT$a"; fi
        a="${a//" $p"/" $HROOT$p"}"
    done
    printf '%s' "$a"
}
case "$cmd" in
    list)
        printf 'VMID       Status     Name\n'
        if [[ -s "$HS/ct_list" ]]; then cat "$HS/ct_list"; fi
        exit 0 ;;
    status)
        if ! exists "$id"; then echo "CT ${id} does not exist" >&2; exit 2; fi
        echo "status: $(cat "$HS/ct_${id}.status")"
        exit 0 ;;
    config)
        if ! exists "$id"; then echo "CT ${id} does not exist" >&2; exit 2; fi
        cat "$HS/ct_${id}.config"
        exit 0 ;;
    create)
        if lever create_fail; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        { echo "TEMPLATE=$tmpl"; printf 'ARG=%s\n' "$@"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"; onboot="0"; net0=""; memory=""; cores=""; swap=""; rootfs=""; unpriv=""
        prev=""
        for a in "$@"; do
            case "$prev" in
                --hostname) hostname="$a" ;; --onboot) onboot="$a" ;; --net0) net0="$a" ;;
                --memory) memory="$a" ;; --cores) cores="$a" ;; --swap) swap="$a" ;;
                --rootfs) rootfs="$a" ;; --unprivileged) unpriv="$a" ;;
            esac
            prev="$a"
        done
        mac="BC:24:11:AA:BB:$(printf '%02X' $((id % 256)))"
        {
            echo "arch: $(cat "$HS/host_arch")"
            echo "hostname: $hostname"
            echo "onboot: $onboot"
            echo "cores: $cores"
            echo "memory: $memory"
            echo "swap: $swap"
            echo "unprivileged: $unpriv"
            echo "rootfs: $rootfs"
            echo "net0: name=eth0,bridge=vmbr0,ip=dhcp,firewall=0,mac=$mac,hwaddr=$mac"
        } > "$HS/ct_${id}.config"
        echo "$id stopped $hostname" >> "$HS/ct_list"
        echo "stopped" > "$HS/ct_${id}.status"
        exit 0 ;;
    start)
        if ! exists "$id"; then echo "mock: CT $id unbekannt" >&2; exit 2; fi
        [[ "${HARNESS_DEBUG:-0}" == "1" ]] && echo "mock-pct start: HS=$HS lever_start_fail=$([[ -e "$HS/lever_start_fail" ]] && echo ja || echo nein)" >&2
        if lever start_fail; then
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            exit 1
        fi
        if lever start_silent_fail; then
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            exit 0
        fi
        echo "running" > "$HS/ct_${id}.status"
        sed -i "s|^$id stopped |$id running |" "$HS/ct_list"
        boot
        exit 0 ;;
    stop)
        if ! exists "$id"; then echo "mock: CT $id unbekannt" >&2; exit 2; fi
        halt
        echo "stopped" > "$HS/ct_${id}.status"
        sed -i "s|^$id running |$id stopped |" "$HS/ct_list"
        exit 0 ;;
    reboot)
        if ! exists "$id"; then echo "mock: CT $id unbekannt" >&2; exit 2; fi
        halt
        n=$(( $(cat "$HS/boot_counter" 2>/dev/null || echo 1) + 1 ))
        echo "$n" > "$HS/boot_counter"
        echo "boot-$n" > "$HS/boot_id"
        echo "running" > "$HS/ct_${id}.status"
        boot
        exit 0 ;;
    destroy)
        if ! exists "$id"; then echo "mock: CT $id unbekannt" >&2; exit 2; fi
        halt
        rm -f "$HS/ct_${id}.status" "$HS/ct_${id}.config" "$HS/ct_${id}.create"
        sed -i "/^$id /d" "$HS/ct_list"
        exit 0 ;;
    push)
        # nach den zwei globalen shifts: $1 = Quelle, $2 = Ziel (Container-ID ist weg)
        if [[ ! -f "$1" ]]; then echo "mock: push: Quelle fehlt: $1" >&2; exit 2; fi
        mkdir -p "$(dirname "$HROOT$2")"
        cp "$1" "$HROOT$2"
        exit 0 ;;
    exec)
        if ! exists "$id"; then echo "Argument 'exec' failed on CT ${id}: configuration does not exist" >&2; exit 255; fi
        if [[ "$(cat "$HS/ct_${id}.status")" != "running" ]]; then
            echo "Argument 'exec' failed on CT ${id}: CT is not running" >&2
            exit 255
        fi
        while [[ "${1:-}" == "--" ]]; do shift; done
        # pct exec <id> -- <BEFEHL> [ARG…]: nach den obigen zwei shifts zeigt
        # $1 auf den BEFEHL. Nur diesen einen Token auf das Mock-Root mappen –
        # "hostname -I" ist ein Befehl mit Argument, kein Pfad.
        set -- "$(rw "$1")" "${@:2}"
        args=("$1"); shift
        for a in "$@"; do args+=("$(rw "$a")"); done
        echo "[pct-exec] ${args[*]}" >> "$HS/calls.log"
        # Boot-ID des "Containers" (liegt sonst im echten /proc)
        if [[ "${args[0]:-}" == "cat" && "${args[1]:-}" == "/proc/sys/kernel/random/boot_id" ]]; then
            cat "$HS/boot_id"
            exit 0
        fi
        # WICHTIG: dem Inner-Script einen PATH VORANSTELLEN, der die Mocks enthält –
        # das Inner-Script hängt /usr/bin:… an, und /usr/bin enthält das echte apt-get.
        exec env HARNESS_ROLE=inner PATH="$INNERBIN:$INNERBIN:/usr/bin:/bin" XENKIO_ROOT="$HROOT" \
            HARNESS_INNERBIN="$INNERBIN" "${args[@]}" ;;
esac
echo "mock-pct: unerwarteter Aufruf: $*" >&2
exit 97
MOCKEOF

    cat > "$HMK/mock-systemctl" <<'MOCKEOF'
#!/usr/bin/env bash
# systemctl-Mock mit Mini-Unit-Interpreter: ExecStartPre/ExecStart der Unit werden
# WIRKLICH ausgeführt (als User= über setpriv) – so läuft der echte nginx im Harness.
# Semantik wie bei systemd: scheitert ExecStartPre, schlägt der Start-Job fehl;
# stirbt ExecStart (Type=simple) direkt nach dem Start, ist der Job trotzdem
# "erfolgreich" – der Fehler zeigt sich erst über is-active/HTTP (wie live).
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
SD="$HS/sysd"
mkdir -p "$SD"
log "$*"
alive() { local pid; pid="$(cat "$SD/$1.pid" 2>/dev/null)" || return 1; [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; }
run_as() { # UNIT BEFEHL…
    local unit="$1"; shift
    local u uid gid
    u="$(sed -n 's/^User=//p' "$HROOT/etc/systemd/system/$unit.service" 2>/dev/null)"
    if [[ "$SETPRIV" == "1" && -n "$u" ]]; then
        uid="$(awk -F: -v n="$u" '$1==n {print $3}' "$HROOT/etc/passwd")"
        gid="$(awk -F: -v n="$u" '$1==n {print $3}' "$HROOT/etc/group")"
        setpriv --reuid "$uid" --regid "$gid" --clear-groups "$@"
    else
        "$@"
    fi
}
start_unit() {
    local unit="$1" file="$HROOT/etc/systemd/system/$1.service" line rd desc uid gid pid
    if [[ ! -f "$file" ]]; then echo "Unit $unit.service not found." >&2; return 1; fi
    if [[ -e "$SD/$unit.masked" ]]; then echo "Unit $unit.service is masked." >&2; return 1; fi
    if alive "$unit"; then return 0; fi
    desc="$(sed -n 's/^Description=//p' "$file")"
    echo "systemd[1]: Starting ${desc}..." >> "$SD/$unit.journal"
    # RuntimeDirectory= : bei jedem Start frisch, gehört dem Service-Benutzer
    rd="$(sed -n 's/^RuntimeDirectory=//p' "$file")"
    if [[ -n "$rd" ]]; then
        rm -rf "$HROOT/run/$rd"
        uid="$(app_uid)"; gid="$(app_gid)"
        install -d -m 0755 -o "${uid:-0}" -g "${gid:-0}" "$HROOT/run/$rd"
    fi
    while IFS= read -r line; do
        if ! run_as "$unit" bash -o pipefail -c "$line" >> "$SD/$unit.journal" 2>&1; then
            echo "systemd[1]: $unit.service: Control process exited, code=exited, status=1/FAILURE" >> "$SD/$unit.journal"
            echo "systemd[1]: $unit.service: Failed with result 'exit-code'." >> "$SD/$unit.journal"
            return 1
        fi
    done < <(sed -n 's/^ExecStartPre=//p' "$file")
    line="$(sed -n 's/^ExecStart=//p' "$file")"
    if [[ -z "$line" ]]; then echo "Unit $unit.service has no ExecStart." >&2; return 1; fi
    run_as "$unit" bash -o pipefail -c "$line" >> "$SD/$unit.journal" 2>&1 </dev/null &
    pid=$!
    /bin/sleep 0.5
    if ! kill -0 "$pid" 2>/dev/null; then
        echo "systemd[1]: $unit.service: Main process exited, code=exited, status=1/FAILURE" >> "$SD/$unit.journal"
        echo "systemd[1]: $unit.service: Failed with result 'exit-code'." >> "$SD/$unit.journal"
        return 0
    fi
    echo "$pid" > "$SD/$unit.pid"
    echo "systemd[1]: Started ${desc}." >> "$SD/$unit.journal"
    return 0
}
stop_unit() {
    local unit="$1" pid i conf
    pid="$(cat "$SD/$unit.pid" 2>/dev/null)" || return 0
    conf="$(sed -n 's/^ExecStart=.*-c \([^ ]*\).*/\1/p' "$HROOT/etc/systemd/system/$unit.service" 2>/dev/null)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        kill -QUIT "$pid" 2>/dev/null
        for i in $(seq 1 50); do
            if ! kill -0 "$pid" 2>/dev/null; then break; fi
            /bin/sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null; fi
    fi
    # Der ExecStart läuft als "bash -c … &": der gemerkte PID ist die Bash, nicht
    # nginx. Deshalb zusätzlich über die Kommandozeile (unique conf-Pfad) beenden.
    if [[ -n "$conf" ]]; then
        pkill -QUIT -f -- "-c ${conf}" 2>/dev/null || true
        for i in $(seq 1 50); do
            pgrep -f -- "-c ${conf}" >/dev/null 2>&1 || break
            /bin/sleep 0.1
        done
        pkill -KILL -f -- "-c ${conf}" 2>/dev/null || true
    fi
    rm -f "$SD/$unit.pid"
    echo "systemd[1]: xenkio.service: Deactivated successfully." >> "$SD/$unit.journal"
    return 0
}
unitname() { local u="${1%.service}"; printf '%s' "$u"; }
quiet=0
case "$1" in
    is-active)
        shift
        if [[ "${1:-}" == "--quiet" ]]; then quiet=1; shift; fi
        u="$(unitname "${1:-xenkio}")"
        if alive "$u"; then
            if [[ $quiet == 0 ]]; then echo "active"; fi
            exit 0
        fi
        if [[ $quiet == 0 ]]; then echo "failed"; fi
        exit 3 ;;
    is-enabled)
        shift
        if [[ "${1:-}" == "--quiet" ]]; then quiet=1; shift; fi
        u="$(unitname "${1:-xenkio}")"
        if [[ -e "$SD/$u.enabled" ]]; then
            if [[ $quiet == 0 ]]; then echo "enabled"; fi
            exit 0
        fi
        if [[ $quiet == 0 ]]; then echo "disabled"; fi
        exit 1 ;;
    enable)
        shift; u="$(unitname "$1")"
        touch "$SD/$u.enabled"
        echo "Created symlink $HROOT/etc/systemd/system/multi-user.target.wants/$u.service → $HROOT/etc/systemd/system/$u.service."
        exit 0 ;;
    disable)
        shift
        now=0
        if [[ "${1:-}" == "--now" ]]; then now=1; shift; fi
        u="$(unitname "$1")"
        rm -f "$SD/$u.enabled"
        if [[ $now == 1 ]]; then stop_unit "$u"; fi
        exit 0 ;;
    mask)
        shift; u="$(unitname "$1")"
        touch "$SD/$u.masked"
        exit 0 ;;
    daemon-reload)
        exit 0 ;;
    start|restart)
        action="$1"; shift; u="$(unitname "$1")"
        if [[ "$action" == "restart" ]]; then stop_unit "$u"; fi
        if start_unit "$u"; then exit 0; fi
        exit 1 ;;
    stop)
        shift; u="$(unitname "$1")"
        stop_unit "$u"
        exit 0 ;;
    status)
        shift; u="$(unitname "$1")"
        desc="$(sed -n 's/^Description=//p' "$HROOT/etc/systemd/system/$u.service" 2>/dev/null)"
        echo "● $u.service - ${desc}"
        if [[ -e "$SD/$u.enabled" ]]; then echo "     Loaded: loaded ($HROOT/etc/systemd/system/$u.service; enabled)"; else echo "     Loaded: loaded ($HROOT/etc/systemd/system/$u.service; disabled)"; fi
        if alive "$u"; then echo "     Active: active (running) since Mock-Boot"; else echo "     Active: failed (Result: exit-code)"; fi
        if [[ -f "$SD/$u.journal" ]]; then tail -n 8 "$SD/$u.journal" | sed 's/^/     /'; fi
        if alive "$u"; then exit 0; fi
        exit 3 ;;
    kill)
        sig="SIGTERM"; u=""
        shift
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -s) sig="${2:-TERM}"; shift 2 ;;
                --kill-who=*) shift ;;
                *) u="$(unitname "$1")"; shift ;;
            esac
        done
        pid="$(cat "$SD/$u.pid" 2>/dev/null)" || exit 0
        if [[ -n "$pid" ]]; then kill -"$sig" "$pid" 2>/dev/null || true; fi
        exit 0 ;;
    boot) # interner Aufruf vom pct-Mock: alle enabled Units starten (Container-Boot)
        for f in "$SD"/*.enabled; do
            if [[ -e "$f" ]]; then
                if ! lever boot_no_autostart; then start_unit "$(basename "$f" .enabled)" || true; fi
            fi
        done
        exit 0 ;;
    shutdown) # interner Aufruf vom pct-Mock: alle laufenden Units stoppen
        for f in "$SD"/*.pid; do
            if [[ -e "$f" ]]; then stop_unit "$(basename "$f" .pid)"; fi
        done
        exit 0 ;;
esac
echo "mock-systemctl: unerwarteter Aufruf: $*" >&2
exit 97
MOCKEOF

    cat > "$HMK/mock-journalctl" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
unit=""; n=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -u) unit="${2%.service}"; shift 2 ;;
        -n) n="$2"; shift 2 ;;
        *) shift ;;
    esac
done
log "journalctl $*"
[[ -n "$unit" ]] || exit 0
f="$HS/sysd/$unit.journal"
if [[ ! -f "$f" ]]; then echo "-- No entries --"; exit 0; fi
if [[ -n "$n" ]]; then tail -n "$n" "$f"; else cat "$f"; fi
exit 0
MOCKEOF

    cat > "$HMK/mock-nginx" <<'MOCKEOF'
#!/usr/bin/env bash
# nginx-Mock für den Harness: führt den ECHTEN nginx als Namespace-Root (uid 0) aus.
# Grund: im User-Namespace scheitert nginx' chown der temp-Verzeichnisse (EPERM),
# wenn es als uid 1000 läuft – als uid 0 legt es sie selbst an. Das entspricht dem
# echten Container, wo systemd den nginx als root startet (User=xenkio in der Unit).
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
NGINX_REAL="$(cat "$HMK/nginx_real")"
log "$*"
exec unshare -rm "$NGINX_REAL" "$@"
MOCKEOF

    cat > "$HMK/mock-install" <<'MOCKEOF'
#!/usr/bin/env bash
# install-Mock: wie GNU install, aber "chown" wird im User-Namespace zum No-Op
# (dort ist jede nicht-0-UID dieselbe Identität – echtes chown scheitert mit EPERM).
# Das Eigentum wird trotzdem gesetzt, soweit es der Namespace erlaubt.
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
mode=""; owner=""; group=""; dirs=0; srcs=(); dst=""
for a in "$@"; do
    case "$a" in
        -d) dirs=1 ;;
        -o) mode=owner ;;
        -g) mode=group ;;
        -m) mode=perm ;;
        --owner=*) owner="${a#--owner=}" ;;
        --group=*) group="${a#--group=}" ;;
        -*) ;;
        *)
            if [[ "$mode" == owner ]]; then owner="$a"; mode=""
            elif [[ "$mode" == group ]]; then group="$a"; mode=""
            elif [[ "$mode" == perm ]]; then mode=""
            else srcs+=("$a"); fi ;;
    esac
done
if [[ ${#srcs[@]} -eq 0 ]]; then exit 1; fi
dst="${srcs[-1]}"
if [[ "$dirs" == "1" ]]; then
    mkdir -p "$dst"
    if [[ -n "$owner" || -n "$group" ]]; then
        # im User-Namespace ohne Wirkung, im echten Container (SETPRIV=1) per chown
        if [[ "$SETPRIV" == "1" ]]; then
            chown "${owner:-0}:${group:-0}" "$dst" 2>/dev/null || true
        fi
    fi
    [[ -n "$perm" ]] && chmod "$perm" "$dst" 2>/dev/null || true
    exit 0
fi
src="${srcs[0]}"
if [[ ${#srcs[@]} -ge 3 ]]; then
    mkdir -p "$dst"
    for f in "${srcs[@]:0:${#srcs[@]}-1}"; do
        cp "$f" "$dst/"
    done
else
    cp "$src" "$dst"
fi
[[ -n "$perm" ]] && chmod "$perm" "$dst" 2>/dev/null || true
exit 0
MOCKEOF

    cat > "$HMK/mock-aptget" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
NGINX_REAL="$(cat "$HMK/nginx_real")"
log "$*"
case "$1" in
    update) exit 0 ;;
    install|remove)
        pkgs=""
        for a in "$@"; do [[ "$a" == -* ]] || pkgs="$pkgs $a"; done
        if lever apt_fail; then
            echo "E: Unable to locate package nginx" >&2
            echo "E: Couldn't find any package by glob 'nginx'" >&2
            exit 100
        fi
        # nginx-common bringt /etc/nginx/mime.types mit, nginx das Binary
        if [[ " $pkgs " == *" nginx "* ]]; then
            mkdir -p "$HROOT/etc/nginx" "$HROOT/usr/sbin"
            cp "$ST/mime_types" "$HROOT/etc/nginx/mime.types"
            if [[ -n "$NGINX_REAL" && -x "$NGINX_REAL" ]]; then
                ln -sf "$NGINX_REAL" "$HROOT/usr/sbin/nginx"
            else
                echo "mock-aptget: NGINX_REAL ist leer – nginx-Binary kann nicht verlinkt werden" >&2
            fi
        fi
        touch "$HS/apt_installed"
        exit 0 ;;
esac
echo "mock-aptget: unerwarteter Aufruf: $*" >&2
exit 97
MOCKEOF

    cat > "$HMK/mock-groupadd" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
name="${!#}"
# GID: neue, freie nicht-0-ID (siehe useradd)
gid=998
while awk -F: '{print $3}' "$HROOT/etc/group" | grep -qx "$gid"; do gid=$((gid - 1)); done
echo "$name:x:$gid:" >> "$HROOT/etc/group"
exit 0
MOCKEOF

    cat > "$HMK/mock-useradd" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
name="${!#}"
home="/nonexistent"; shell="/usr/sbin/nologin"; gid=0
prev=""
for a in "$@"; do
    case "$prev" in
        --home-dir) home="$a" ;;
        --shell) shell="$a" ;;
        --gid) gid="$(awk -F: -v n="$a" '$1==n {print $3}' "$HROOT/etc/group")" ;;
    esac
    prev="$a"
done
# UID/GID: im echten Container systemweit eindeutig. Der Harness vergibt eine
# nicht-0-UID, damit "install -o <uid>" (Dateieigentum) real getestet wird –
# im User-Namespace ist jede nicht-0-UID dieselbe Identität.
uid=999
while awk -F: '{print $3}' "$HROOT/etc/passwd" | grep -qx "$uid"; do uid=$((uid - 1)); done
gid="$(awk -F: -v n="$name" '$1==n {print $3; exit}' "$HROOT/etc/group")"
echo "$name:x:$uid:$gid::$home:$shell" >> "$HROOT/etc/passwd"
exit 0
MOCKEOF

    cat > "$HMK/mock-id" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
if [[ "${1:-}" == "-u" ]]; then
    uid="$(awk -F: -v n="$2" '$1==n {print $3; exit}' "$HROOT/etc/passwd")"
    if [[ -n "$uid" ]]; then
        echo "$uid"
        exit 0
    fi
    echo "id: '$2': no such user" >&2
    exit 1
fi
exit 1
MOCKEOF

    cat > "$HMK/mock-getent" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
db="$1"; key="$2"
case "$db" in
    group|passwd)
        line="$(awk -F: -v n="$key" '$1==n' "$HROOT/etc/$db")"
        if [[ -n "$line" ]]; then echo "$line"; exit 0; fi
        exit 2 ;;
    hosts)
        echo "[getent-hosts] $key" >> "$HS/calls.log"
        case "$(cat "$HS/getent_mode" 2>/dev/null)" in
            ok) echo "140.82.121.3 $key"; exit 0 ;;
            flaky)
                # erst zwei Aussetzer, danach stabil – so verhält sich ein
                # "flaky" DNS, das sich wieder fängt (kein endloses Auf/Ab).
                c=$(( $(cat "$HS/getent_counter" 2>/dev/null || echo 0) + 1 ))
                echo "$c" > "$HS/getent_counter"
                if [[ "$c" -gt 2 ]]; then echo "140.82.121.3 $key"; exit 0; fi
                exit 2 ;;
            *) exit 2 ;;
        esac ;;
esac
exit 2
MOCKEOF

    cat > "$HMK/mock-hostname" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
if [[ "${1:-}" == "-I" ]]; then
    cat "$HS/ct_ip"
    exit 0
fi
cat "$HS/ct_hostname"
exit 0
MOCKEOF

    cat > "$HMK/mock-wget" <<'MOCKEOF'
#!/usr/bin/env bash
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
log "$*"
url=""; out=""; prev=""
for a in "$@"; do
    case "$a" in http://*|https://*) url="$a" ;; esac
    if [[ "$prev" == "-O" ]]; then out="$a"; fi
    prev="$a"
done
src="$(cat "$HS/wget_fixture" 2>/dev/null)"
if [[ -n "$src" && -f "$src" && -n "$out" ]]; then
    cp "$src" "$out"
    exit 0
fi
echo "mock-wget: keine Vorlage für $url" >&2
exit 8
MOCKEOF

    cat > "$HMK/mock-curl" <<'MOCKEOF'
#!/usr/bin/env bash
# curl-Mock: ghcr.io wird aus Fixtures bedient (Tabelle $HS/reg/<index>.tsv);
# Aufrufe gegen 127.0.0.1/localhost gehen an das ECHTE curl durch.
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
REALCURL="$(cat "$ST/realcurl")"
url=""; out=""; hdr=""; head=0; mode=""
for a in "$@"; do
    case "$mode" in
        out) out="$a"; mode=""; continue ;;
        hdr) hdr="$a"; mode=""; continue ;;
    esac
    case "$a" in
        http://*|https://*) url="$a" ;;
        -o) mode=out ;;
        -D) mode=hdr ;;
        -I|--head) head=1 ;;
        -[A-Za-z]*I*) head=1 ;;   # kombinierte Flags wie -fsSI
    esac
done
log "$*"
case "$url" in
    *127.0.0.*|*localhost*)
        exec "$REALCURL" "$@" ;;
esac
fail() { echo "curl: (22) The requested URL returned error: $1" >&2; exit 22; }
[[ -n "$url" ]] || { echo "mock-curl: keine URL in: $*" >&2; exit 22; }
if [[ "$url" == *"/token"* ]]; then
    if lever registry_down; then fail 500; fi
    if [[ -n "$out" ]]; then
        printf '{"token":"harness-anon-token"}' > "$out"
    else
        printf '{"token":"harness-anon-token"}'
    fi
    exit 0
fi
if [[ "$url" == *"/tags/list"* ]]; then
    printf '%s' '{"name":"irham3/xenkio","tags":["1.1.0","1.1","latest","sha-f15674a"]}'
    exit 0
fi
reg="$ST/reg"
idx="$reg/index.tsv"
if lever registry_new_export; then idx="$reg/index-v2.tsv"; fi
if lever index_arm64_only; then idx="$reg/index-arm64only.tsv"; fi
if lever no_html_layer; then idx="$reg/index-nohtml.tsv"; fi
key=""
case "$url" in
    */manifests/*) ref="${url##*/}"; if [[ "$ref" == sha256:* ]]; then key="digest:$ref"; else key="tag:$ref"; fi ;;
    */blobs/*)     key="blob:${url##*/}" ;;
    *) echo "mock-curl: unerwartete URL: $url" >&2; exit 22 ;;
esac
if lever registry_down; then fail 503; fi
row="$(awk -F'\t' -v k="$key" '$1==k' "$idx")"
if [[ -z "$row" ]]; then
    if [[ "$url" == *"/manifests/"* ]]; then echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; fi
    fail 404
fi
IFS=$'\t' read -r _ file digest ctype <<< "$row"
f="$reg/$file"
if [[ ! -f "$f" ]]; then fail 404; fi
if [[ "$key" == blob:* && -f "$HS/corrupt_blob" ]] && grep -q "${key#blob:}" "$HS/corrupt_blob"; then
    # SHA256-Prüfung im Installer muss anschlagen
    if [[ -n "$out" ]]; then head -c 100 "$f" > "$out"; else head -c 100 "$f"; fi
    exit 0
fi
if [[ -n "$hdr" ]]; then
    {
        printf 'HTTP/2 200\r\n'
        printf 'docker-content-digest: %s\r\n' "$digest"
        printf 'content-type: %s\r\n' "$ctype"
        printf 'content-length: %s\r\n\r\n' "$(stat -c %s "$f")"
    } > "$hdr"
fi
if [[ "$head" == "1" ]]; then
    printf 'HTTP/2 200\r\ndocker-content-digest: %s\r\ncontent-type: %s\r\ncontent-length: %s\r\n\r\n' "$digest" "$ctype" "$(stat -c %s "$f")"
    exit 0
fi
if [[ -n "$out" ]]; then cp "$f" "$out"; else cat "$f"; fi
exit 0
MOCKEOF

    chmod 0755 "$HMK"/mock-* "$HMK/lib.sh"
}
