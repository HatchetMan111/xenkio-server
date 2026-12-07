#!/usr/bin/env bash
# =============================================================================
#  🧪 E2E-Prüfungen gegen den laufenden nginx im Harness
#  Läuft IM User-Namespace nach dem Installer (Hook) mit dem echten curl und
#  prüft, was der Nutzer später sieht: Startseite, Header, clean URLs,
#  Redirects, 404, COOP/COEP, Content-Types, gzip, HTTPS mit der lokalen CA.
#  Aufruf:  e2e.sh HTTP-PORT HTTPS-PORT      (HTTPS-PORT 0 = HTTPS aus)
#  Ausgabe: "E2E_OK <Prüfung>" / "E2E_FAIL <Prüfung> – Detail"
#  Exit-Code = Anzahl der fehlgeschlagenen Prüfungen
# =============================================================================
# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -u
PORT="${1:?HTTP-Port}"
HTTPS="${2:?HTTPS-Port (0 = aus)}"
HROOT="${XENKIO_ROOT:?XENKIO_ROOT fehlt}"
TLS="$HROOT/etc/xenkio/tls"
IP="${XENKIO_CT_IP:-127.0.0.2}"
U="http://${IP}:${PORT}"
FAIL=0
ok()  { echo "E2E_OK $*"; }
bad() { echo "E2E_FAIL $*"; FAIL=$((FAIL + 1)); }
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@"; }
has() { # NAME ERWARTET TEXT
    if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1 – „${2}“ nicht enthalten in: ${3:0:160}"; fi
}
lacks() { # NAME NICHT-ERWARTET TEXT
    if [[ "$3" != *"$2"* ]]; then ok "$1"; else bad "$1 – „${2}“ sollte fehlen"; fi
}

c="$(code "$U/")"
if [[ "$c" == "200" ]]; then ok "Startseite → 200"; else bad "Startseite → ${c:-000}"; fi
H="$(curl -sI --max-time 5 "$U/")"
has "X-Frame-Options" "X-Frame-Options: SAMEORIGIN" "$H"
has "X-Content-Type-Options" "X-Content-Type-Options: nosniff" "$H"
has "Referrer-Policy" "Referrer-Policy: strict-origin-when-cross-origin" "$H"
has "Permissions-Policy (camera=self)" "camera=(self)" "$H"
has "Cache-Control Startseite (1 h)" "Cache-Control: public, max-age=3600" "$H"
lacks "keine nginx-Version im Server-Header" "nginx/1" "$H"
lacks "Startseite ohne COOP" "Cross-Origin-Opener-Policy" "$H"
BODY="$(curl -s --max-time 10 "$U/")"
has "Startseite enthält Xenkio" "Xenkio" "$BODY"

c="$(code "$U/tools/merge-pdf")"
if [[ "$c" == "200" ]]; then ok "Tool-Seite (clean URL) → 200"; else bad "Tool-Seite (clean URL) → ${c:-000}"; fi
c="$(code "$U/tools/merge-pdf/")"
if [[ "$c" == "301" ]]; then ok "Schrägstrich → 301"; else bad "Schrägstrich → ${c:-000}"; fi
loc="$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 5 "$U/tools/merge-pdf/" | sed "s|${U}||")"
if [[ "$loc" == "/tools/merge-pdf" ]]; then ok "Redirect-Ziel /tools/merge-pdf (ohne Host)"; else bad "Redirect-Ziel = ${loc:-<leer>}"; fi
c="$(code "$U/tools/og-generator")"
if [[ "$c" == "301" ]]; then ok "Alt-Slug /tools/og-generator → 301"; else bad "Alt-Slug /tools/og-generator → ${c:-000}"; fi
loc="$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 5 "$U/tools/og-generator")"
if [[ "$loc" == *"/tools/meta-tag-generator" ]]; then ok "og-generator → meta-tag-generator"; else bad "og-generator → ${loc:-<leer>}"; fi
c="$(code "$U/diese-gibt-es-nicht")"
if [[ "$c" == "404" ]]; then ok "unbekannte Seite → 404"; else bad "unbekannte Seite → ${c:-000}"; fi
has "404 liefert die Xenkio-Fehlerseite" "Xenkio" "$(curl -s --max-time 5 "$U/diese-gibt-es-nicht")"
HV="$(curl -sI --max-time 5 "$U/tools/video-compressor")"
has "Video-Kompressor: COEP require-corp" "Cross-Origin-Embedder-Policy: require-corp" "$HV"
has "Video-Kompressor: COOP same-origin" "Cross-Origin-Opener-Policy: same-origin" "$HV"
lacks "Normale Tool-Seite ohne COEP" "Cross-Origin-Embedder-Policy" "$H"

ASSET="$(printf '%s' "$BODY" | grep -oE '/_next/static/[^" <>]+\.js' | head -n 1)"
if [[ -z "$ASSET" ]]; then
    bad "JS-Asset in der Startseite gefunden"
else
    ok "JS-Asset in der Startseite gefunden (${ASSET})"
    CT="$(curl -s -o /dev/null -w '%{http_code} %{content_type}' --max-time 10 "$U${ASSET}")"
    has "JS-Asset → 200" "200 " "$CT"
    has "JS-Asset → Content-Type javascript" "javascript" "$CT"
    has "JS-Asset → Cache-Control immutable" "Cache-Control: public, max-age=31536000, immutable" "$(curl -sI --max-time 5 "$U${ASSET}")"
    GZ="$(curl -s -o /dev/null -H 'Accept-Encoding: gzip' -w '%{size_download}' --max-time 10 "$U${ASSET}")"
    RAW="$(curl -s -o /dev/null -w '%{size_download}' --max-time 10 "$U${ASSET}")"
    if [[ "$GZ" -lt "$RAW" ]]; then ok "gzip aktiv (${RAW} → ${GZ} Bytes)"; else bad "gzip nicht aktiv (${RAW} → ${GZ} Bytes)"; fi
fi
has "mjs → text/javascript" "text/javascript" "$(curl -s -o /dev/null -w '%{content_type}' --max-time 5 "$U/pdf.worker.min.mjs")"
SVG="$(cd "$HROOT/opt/xenkio/app" 2>/dev/null && find . -name '*.svg' -type f | head -n 1 || true)"
if [[ -z "$SVG" ]]; then
    ok "svg → übersprungen (kein svg im Export)"
elif [[ "$(code "$U${SVG#.}")" == "200" ]]; then
    ok "svg → 200 (${SVG#.})"
else
    bad "svg → kein 200 (${SVG#.})"
fi
if [[ -e "$HROOT/opt/xenkio/app/.wh.stale.html" ]]; then bad "Whiteout-Datei .wh.stale.html NICHT im Export"; else ok "Whiteout-Datei .wh.stale.html NICHT im Export"; fi

if [[ "$HTTPS" != "0" ]]; then
    S="https://${IP}:${HTTPS}"
    c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert "$TLS/ca.pem" "$S/")"
    if [[ "$c" == "200" ]]; then ok "HTTPS mit lokaler CA (ohne -k) → 200"; else bad "HTTPS mit lokaler CA → ${c:-000}"; fi
    curl -s -o /dev/null --max-time 5 "$S/" >/dev/null 2>&1 && rc=0 || rc=$?
    if [[ "$rc" == "60" ]]; then ok "HTTPS ohne CA-Datei → Zertifikatsfehler (curl 60)"; else bad "HTTPS ohne CA-Datei → curl-Exit ${rc} (erwartet 60)"; fi
    c="$(code "$U/xenkio-ca.pem")"
    if [[ "$c" == "200" ]]; then ok "/xenkio-ca.pem → 200"; else bad "/xenkio-ca.pem → ${c:-000}"; fi
    a="$(sha256sum "$TLS/ca.pem" | cut -d' ' -f1)"
    b="$(curl -s --max-time 5 "$U/xenkio-ca.pem" | sha256sum | cut -d' ' -f1)"
    if [[ -n "$b" && "$a" == "$b" ]]; then ok "heruntergeladene CA = CA im Container"; else bad "heruntergeladene CA weicht ab"; fi
    SAN="$("$HROOT/usr/local/sbin/xenkio-tls-refresh" --show | sed -n 's/^SAN: //p')"
    has "Server-Zertifikat gilt für die Container-IP ${IP}" "IP:${IP}" "$SAN"
    if openssl verify -CAfile "$TLS/ca.pem" "$TLS/server.pem" >/dev/null 2>&1; then ok "Zertifikatskette gültig (openssl verify)"; else bad "Zertifikatskette ungültig"; fi
    if [[ "$(stat -c %a "$TLS/ca.key")" == "600" ]]; then ok "CA-Schlüssel hat Modus 600"; else bad "CA-Schlüssel hat Modus $(stat -c %a "$TLS/ca.key")"; fi
else
    c="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://${IP}:${HTTPS}/" || true)"
    if [[ "$c" == "000" ]]; then ok "HTTPS aus: Port geschlossen"; else bad "HTTPS aus, aber Port antwortet (${c})"; fi
    c="$(code "$U/xenkio-ca.pem")"
    if [[ "$c" == "404" ]]; then ok "HTTPS aus: kein /xenkio-ca.pem"; else bad "HTTPS aus, aber /xenkio-ca.pem → ${c:-000}"; fi
fi
exit "$FAIL"
