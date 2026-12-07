#!/usr/bin/env bash
# =============================================================================
#  🧪 Xenkio-Proxmox – Fixtures und Runner-Skripte für den Harness
#  Wird von harness/run.sh gesourct. build_fixtures NGINX_BIN MIME_TYPES legt an:
#    $PRISTINE           frisches "Container-Dateisystem" (Vorlage für $HROOT)
#    $HS/reg/            Registry-Fixtures: Image-Index, Manifeste, Schichten
#    $HMK/ct-wipe.sh      Container zurücksetzen (im User-Namespace ausführen)
#    $HMK/case-inner.sh   Case-Runner im User-Namespace
#
#  Mit XENKIO_REAL_LAYERS=<Verzeichnis> werden statt des synthetischen Exports
#  die ECHTEN amd64-Schichten des Xenkio-Images verwendet (Download einmalig
#  via smoke.sh; braucht layer-0..9.tgz, manifest-amd64.json, config.json).
# =============================================================================
build_fixtures() {
    local nginx="$1" mime="$2"
    local fx="$HMK/fixture-src" reg="$HMK/static/reg"
    PRISTINE="$HMK/pristine"
    rm -rf "$PRISTINE" "$fx"
    mkdir -p "$HMK/static" "$PRISTINE/etc/logrotate.d" "$PRISTINE/etc/systemd/system" "$PRISTINE/run" \
             "$PRISTINE/usr/sbin" "$PRISTINE/usr/local/sbin" "$PRISTINE/root" "$PRISTINE/var/log" \
             "$PRISTINE/etc/dhcp" "$fx" "$reg"
    printf 'root:x:0:0:root:/root:/bin/bash\nnobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n' > "$PRISTINE/etc/passwd"
    printf 'root:x:0:\nnogroup:x:65534:\n' > "$PRISTINE/etc/group"
    printf 'nameserver 1.1.1.1\n' > "$PRISTINE/etc/resolv.conf"
    ln -s "$nginx" "$PRISTINE/usr/sbin/nginx"
    cp "$mime" "$HMK/static/mime_types"

    dg() { printf 'sha256:%s' "$(sha256sum "$1" | cut -d' ' -f1)"; }
    local CT_IDX="application/vnd.oci.image.index.v1+json"
    local CT_MAN="application/vnd.oci.image.manifest.v1+json"
    local CT_LAYER="application/vnd.oci.image.layer.v1.tar+gzip"
    local CT_CFG="application/vnd.oci.image.config.v1+json"
    local BLOBS="" MANS=""
    add_blob() { BLOBS+="blob:$(dg "$1")"$'\t'"$(basename "$1")"$'\t'"$(dg "$1")"$'\t'"${2:-$CT_LAYER}"$'\n'; }
    add_man() { MANS+="digest:$(dg "$1")"$'\t'"$(basename "$1")"$'\t'"$(dg "$1")"$'\t'"$CT_MAN"$'\n'; }
    mk_layer() { # NAME QUELLVERZEICHNIS PFADE… → $reg/L-NAME.tgz, gibt Digest aus
        local name="$1" dir="$2"
        shift 2
        tar --owner=0 --group=0 --numeric-owner --mtime='2026-12-02 09:47:00' -C "$dir" -czf "$reg/L-$name.tgz" "$@"
        dg "$reg/L-$name.tgz"
    }
    mk_manifest() { # AUSGABEDATEI CONFIG-DATEI SCHICHT-DATEIEN…
        local out="$1" cfg="$2" layers="[]" f
        shift 2
        for f in "$@"; do
            add_blob "$f" "$CT_LAYER"     # Schichten müssen in der Registry-Tabelle stehen
            layers="$(jq -c --arg d "$(dg "$f")" --argjson s "$(stat -c %s "$f")" \
                      '. + [{mediaType:"application/vnd.oci.image.layer.v1.tar+gzip", digest:$d, size:$s}]' <<< "$layers")"
        done
        jq -n --arg c "$(dg "$cfg")" --argjson cs "$(stat -c %s "$cfg")" --argjson l "$layers" \
           '{schemaVersion:2, mediaType:"application/vnd.oci.image.manifest.v1+json", config:{mediaType:"application/vnd.oci.image.config.v1+json", digest:$c, size:$cs}, layers:$l}' > "$out"
        add_man "$out"
    }
    mk_index() { # AUSGABEDATEI DIGEST_AMD64 DIGEST_ARM64
        jq -n --arg a "$2" --arg b "$3" \
           '{schemaVersion:2, mediaType:"application/vnd.oci.image.index.v1+json", manifests:[
              {mediaType:"application/vnd.oci.image.manifest.v1+json", digest:$a, size:2000, platform:{architecture:"amd64", os:"linux"}},
              {mediaType:"application/vnd.oci.image.manifest.v1+json", digest:$b, size:2000, platform:{architecture:"arm64", os:"linux"}}]}' > "$1"
    }
    write_index() { # ZIEL-TSV INDEX-DATEI
        local id t
        id="$(dg "$2")"
        {
            for t in latest 1.1.0 1.1 sha-f15674a; do
                printf 'tag:%s\t%s\t%s\t%s\n' "$t" "$(basename "$2")" "$id" "$CT_IDX"
            done
            printf 'digest:%s\t%s\t%s\t%s\n' "$id" "$(basename "$2")" "$id" "$CT_IDX"
            printf '%s' "$MANS"
            printf '%s' "$BLOBS"
        } > "$1"
    }
    # Synthetischer statischer Export (wie out/ von Next.js)
    build_export() { # VERZEICHNIS VERSION
        local d="$1" v="$2" slug i
        mkdir -p "$d/_next/static/chunks" "$d/_next/static/media" "$d/tools" "$d/art"
        cat > "$d/index.html" <<HTML
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"/>
<title>Xenkio: free browser tools for PDFs, images and code</title>
<link rel="stylesheet" href="/_next/static/chunks/styles-XYZ789.css"/>
<script src="/_next/static/chunks/app-ABC123.js" async=""></script>
<script src="/_next/static/chunks/lazy-D${v//./}.js" async=""></script>
</head><body><main><h1>Xenkio</h1><p>Harness-Fixture des statischen Exports, Version ${v}.</p></main></body></html>
HTML
        for slug in merge-pdf meta-tag-generator video-compressor json-formatter; do
            printf '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"/><title>%s | Xenkio</title><link rel="stylesheet" href="/_next/static/chunks/styles-XYZ789.css"/></head><body><main><h1>%s</h1><p>Tool-Seite (Fixture %s)</p></main></body></html>\n' \
                "$slug" "$slug" "$v" > "$d/tools/$slug.html"
        done
        printf '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"/><title>404: This page could not be found | Xenkio</title></head><body><main><h1>404</h1></main></body></html>\n' > "$d/404.html"
        printf 'body{font-family:sans-serif;margin:2rem}\n' > "$d/_next/static/chunks/styles-XYZ789.css"
        : > "$d/_next/static/chunks/app-ABC123.js"
        for i in $(seq 1 300); do
            printf '// Zeile %s – Fülltext für den gzip-Test, damit die Datei deutlich größer als ihr gzip-Strom ist.\n' "$i" >> "$d/_next/static/chunks/app-ABC123.js"
        done
        printf 'window.__xenkioLazy = "%s";\n' "$v" > "$d/_next/static/chunks/lazy-D${v//./}.js"
        printf 'self.__xenkioWorker = true;\n' > "$d/pdf.worker.min.mjs"
        # favicon: der Browser fragt sie automatisch an – ohne Datei gäbe es 404-Rauschen
        printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><rect width="8" height="8" fill="#111"/></svg>\n' > "$d/favicon.ico"
        printf '{"name":"Xenkio","start_url":"/","display":"standalone"}\n' > "$d/manifest.webmanifest"
        printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><rect width="8" height="8" fill="#000"/></svg>\n' > "$d/art/logo.svg"
        # Whiteout-Falle: darf NIE in app/ landen
        printf 'whiteout\n' > "$d/.wh.stale.html"
    }

    if [[ -n "${XENKIO_REAL_LAYERS:-}" && -f "$XENKIO_REAL_LAYERS/manifest-amd64.json" ]]; then
        local i n
        echo ">>> Harness: ECHTE Image-Schichten aus $XENKIO_REAL_LAYERS"
        cp "$XENKIO_REAL_LAYERS/manifest-amd64.json" "$reg/manifest-amd64-real.json"
        add_man "$reg/manifest-amd64-real.json"
        n="$(jq '.layers | length' "$reg/manifest-amd64-real.json")"
        for ((i = 0; i < n; i++)); do
            cp "$XENKIO_REAL_LAYERS/layer-$i.tgz" "$reg/L-real-$i.tgz"
            add_blob "$reg/L-real-$i.tgz" "$(jq -r ".layers[$i].mediaType" "$reg/manifest-amd64-real.json")"
        done
        if [[ -f "$XENKIO_REAL_LAYERS/config.json" ]]; then
            cp "$XENKIO_REAL_LAYERS/config.json" "$reg/config-real.json"
            add_blob "$reg/config-real.json" "$CT_CFG"
        fi
        # Index + Tag-Tabelle: der echte Build steht als "real" in der Registry
        mk_index "$reg/index-real.json" "$(dg "$reg/manifest-amd64-real.json")" "$(dg "$reg/manifest-amd64-real.json")"
        write_index "$reg/index-real.tsv" "$reg/index-real.json"
        cp "$reg/index-real.tsv" "$reg/index.tsv"
        # Update- und Negativ-Fälle: synthetische Exporte bleiben nutzbar
        local src2="$fx/layers2"
        mkdir -p "$src2/export/usr/share/nginx/html"
        build_export "$src2/export/usr/share/nginx/html" "1.1.1"
        mk_layer export2 "$src2/export" usr
        jq -n '{architecture:"amd64", os:"linux", config:{Labels:{"org.opencontainers.image.version":"1.1.1","org.opencontainers.image.revision":"1111111222223333444455556666777788889999","org.opencontainers.image.source":"https://github.com/irham3/xenkio"}}}' > "$reg/config-2.json"
        add_blob "$reg/config-2.json" "$CT_CFG"
        mk_manifest "$reg/manifest-amd64-2.json" "$reg/config-2.json" "$reg/L-real-0.tgz" "$reg/L-export2.tgz"
        mk_index "$reg/index-2.json" "$(dg "$reg/manifest-amd64-2.json")" "$(dg "$reg/manifest-amd64-2.json")"
        write_index "$reg/index-v2.tsv" "$reg/index-2.json"
        # ohne Export: nur die kleinen Metadaten-Schichten (2–6, je < 2 KB) –
        # die enthalten garantiert kein usr/share/nginx/html
        mk_manifest "$reg/manifest-amd64-nohtml.json" "$reg/config-real.json" \
            "$reg/L-real-2.tgz" "$reg/L-real-3.tgz" "$reg/L-real-4.tgz" "$reg/L-real-5.tgz" "$reg/L-real-6.tgz"
        mk_index "$reg/index-nohtml.json" "$(dg "$reg/manifest-amd64-nohtml.json")" "$(dg "$reg/manifest-amd64-nohtml.json")"
        write_index "$reg/index-nohtml.tsv" "$reg/index-nohtml.json"
        # arm64-only: derselbe Inhalt, aber ohne amd64-Plattform im Index
        jq -n --arg d "$(dg "$reg/manifest-amd64-real.json")" \
           '{schemaVersion:2, mediaType:"application/vnd.oci.image.index.v1+json", manifests:[
              {mediaType:"application/vnd.oci.image.manifest.v1+json", digest:$d, size:2000, platform:{architecture:"arm64", os:"linux"}}]}' \
           > "$reg/index-arm64only.json"
        write_index "$reg/index-arm64only.tsv" "$reg/index-arm64only.json"
    else
        local src="$fx/layers"
        mkdir -p "$src/base-amd64/etc/nginx/conf.d" "$src/base-arm64/etc/nginx/conf.d" \
                 "$src/base-html/usr/share/nginx/html" "$src/export/usr/share/nginx/html"
        echo "server { listen 80; }" > "$src/base-amd64/etc/nginx/conf.d/default.conf"
        echo "server { listen 80; } /* arm64 */" > "$src/base-arm64/etc/nginx/conf.d/default.conf"
        echo "<h1>Welcome to nginx!</h1>" > "$src/base-html/usr/share/nginx/html/index.html"
        echo "<h1>50x</h1>" > "$src/base-html/usr/share/nginx/html/50x.html"
        build_export "$src/export/usr/share/nginx/html" "1.1.0"
        mkdir -p "$src/export2/usr/share/nginx/html"
        build_export "$src/export2/usr/share/nginx/html" "1.1.1"
        mk_layer base-amd64 "$src/base-amd64" etc
        mk_layer base-arm64 "$src/base-arm64" etc
        mk_layer base-html "$src/base-html" usr
        mk_layer export1 "$src/export" usr
        mk_layer export2 "$src/export2" usr
        jq -n '{architecture:"amd64", os:"linux", config:{Labels:{"org.opencontainers.image.version":"1.1.0","org.opencontainers.image.revision":"f15674a0560dd646a64a9f1a9d66e4db4be6d1e5","org.opencontainers.image.source":"https://github.com/irham3/xenkio"}}}' > "$reg/config-1.json"
        jq -n '{architecture:"amd64", os:"linux", config:{Labels:{"org.opencontainers.image.version":"1.1.1","org.opencontainers.image.revision":"1111111222223333444455556666777788889999","org.opencontainers.image.source":"https://github.com/irham3/xenkio"}}}' > "$reg/config-2.json"
        add_blob "$reg/config-1.json" "$CT_CFG"
        add_blob "$reg/config-2.json" "$CT_CFG"
        mk_manifest "$reg/manifest-amd64-1.json" "$reg/config-1.json" "$reg/L-base-amd64.tgz" "$reg/L-base-html.tgz" "$reg/L-export1.tgz"
        mk_manifest "$reg/manifest-arm64-1.json" "$reg/config-1.json" "$reg/L-base-arm64.tgz" "$reg/L-base-html.tgz" "$reg/L-export1.tgz"
        mk_manifest "$reg/manifest-amd64-2.json" "$reg/config-2.json" "$reg/L-base-amd64.tgz" "$reg/L-base-html.tgz" "$reg/L-export2.tgz"
        mk_manifest "$reg/manifest-arm64-2.json" "$reg/config-2.json" "$reg/L-base-arm64.tgz" "$reg/L-base-html.tgz" "$reg/L-export2.tgz"
        # ohne html-Anteil: nur Basis-Schichten (neuer, unverständlicher Image-Aufbau)
        mk_manifest "$reg/manifest-amd64-nohtml.json" "$reg/config-1.json" "$reg/L-base-amd64.tgz" "$reg/L-base-arm64.tgz"
        mk_index "$reg/index-1.json" "$(dg "$reg/manifest-amd64-1.json")" "$(dg "$reg/manifest-arm64-1.json")"
        mk_index "$reg/index-2.json" "$(dg "$reg/manifest-amd64-2.json")" "$(dg "$reg/manifest-arm64-2.json")"
        # echter arm64-only-Index: KEIN amd64-Eintrag (Plattform-Feld korrekt)
        jq -n --arg d "$(dg "$reg/manifest-arm64-1.json")" \
           '{schemaVersion:2, mediaType:"application/vnd.oci.image.index.v1+json", manifests:[
              {mediaType:"application/vnd.oci.image.manifest.v1+json", digest:$d, size:2000, platform:{architecture:"arm64", os:"linux"}}]}' \
           > "$reg/index-arm64only.json"
        mk_index "$reg/index-nohtml.json" "$(dg "$reg/manifest-amd64-nohtml.json")" "$(dg "$reg/manifest-arm64-1.json")"
        write_index "$reg/index.tsv" "$reg/index-1.json"
        write_index "$reg/index-v2.tsv" "$reg/index-2.json"
        write_index "$reg/index-arm64only.tsv" "$reg/index-arm64only.json"
        write_index "$reg/index-nohtml.tsv" "$reg/index-nohtml.json"
    fi
    # Schicht für den SHA256-Negativtest (im echten Image: oberste Schicht = Export)
    if [[ -f "$reg/L-export1.tgz" ]]; then
        dg "$reg/L-export1.tgz" > "$HMK/static/corrupt_blob_digest"
    elif [[ -f "$reg/L-real-$((n - 1)).tgz" ]]; then
        dg "$reg/L-real-$((n - 1)).tgz" > "$HMK/static/corrupt_blob_digest"
    fi

    # ── Runner-Skripte ─────────────────────────────────────────────────────
    cat > "$HMK/ct-wipe.sh" <<'WIPEEOF'
#!/usr/bin/env bash
# Container zurücksetzen (im User-Namespace): Services stoppen, Dateisystem neu
HS="${HARNESS_STATE:?}"; HMK="$(dirname "$HS")"; . "$HMK/lib.sh"
"$INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true
rm -rf "$HARNESS_ROOT"
cp -a "$HARNESS_PRISTINE" "$HARNESS_ROOT"
WIPEEOF
    cat > "$HMK/case-inner.sh" <<'CASEEOF'
#!/usr/bin/env bash
# Case-Runner IM User-Namespace: Installer starten → E2E-Hook → Services stoppen
set -u
rc=0
[[ "${HARNESS_DEBUG:-0}" == "1" ]] && echo "case-inner: HARNESS_SCRIPT=$HARNESS_SCRIPT HARNESS_FORM=$HARNESS_FORM HARNESS_CASE_DIR=$HARNESS_CASE_DIR" >&2
# Der Installer bekommt eine LEERE Umgebung (keine Profil-Funktionen wie
# grep→ugrep) – nur Mock-PATH und die Harness-Variablen.
[[ "${HARNESS_DEBUG:-0}" == "1" ]] && echo "ENVCLEAN HARNESS_STATE=$HARNESS_STATE" >&2
ENVCLEAN=(env -i PATH="$HARNESS_HOSTBIN:/usr/bin:/bin" HOME=/nonexistent TERM=dumb
          HARNESS_STATE="$HARNESS_STATE" HARNESS_ROOT="$HARNESS_ROOT" HARNESS_SETPRIV="$HARNESS_SETPRIV"
          HARNESS_INNERBIN="$HARNESS_INNERBIN"
          XENKIO_LOG_FILE="$HARNESS_CASE_DIR/installer.log")
ENVCLEAN+=(XENKIO_NO_SETPRIV="${NO_SETPRIV:-1}")
case "$HARNESS_FORM" in
    arg0)     "${ENVCLEAN[@]}" bash -c "$(cat "$HARNESS_SCRIPT")" "$@" || rc=$? ;;
    dashdash) "${ENVCLEAN[@]}" bash -c "$(cat "$HARNESS_SCRIPT")" -- "$@" || rc=$? ;;
    *)        "${ENVCLEAN[@]}" bash "$HARNESS_SCRIPT" "$@" || rc=$? ;;
esac
echo "$rc" > "$HARNESS_CASE_DIR/exit"
if grep -q . "$HARNESS_CASE_DIR/hook.sh" 2>/dev/null; then
    PATH=/usr/bin:/bin HARNESS_RC="$rc" XENKIO_ROOT="$HARNESS_ROOT" bash "$HARNESS_CASE_DIR/hook.sh" \
        > "$HARNESS_CASE_DIR/hook.log" 2>&1 || true
fi
if [[ "${KEEP_SERVICES:-0}" != "1" ]]; then
    "$HARNESS_INNERBIN/systemctl" shutdown >/dev/null 2>&1 || true
fi
exit "$rc"
CASEEOF
    chmod 0755 "$HMK/ct-wipe.sh" "$HMK/case-inner.sh"
}
