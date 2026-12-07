# 🧰 Xenkio auf Proxmox VE

One-Click-Installer für **[Xenkio](https://github.com/irham3/xenkio)** – über 130
Browser-Werkzeuge für PDF, Bilder, Video, Text und Code. Alles läuft **lokal im
Container**: kein Konto, keine Cloud, keine Uploads der eigenen Dateien.

Der Installer legt einen **LXC-Container** an, zieht den offiziellen statischen
Build direkt aus der Registry (`ghcr.io/irham3/xenkio`) und liefert ihn über
einen schlanken Debian-nginx aus. Kein Docker, kein Node, kein Build im Container.

## Einzeiler (auf dem Proxmox-Host)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Xenkio-Proxmox/main/install/xenkio.sh)"
```

Danach steht die Web-UI unter der am Ende angezeigten Adresse bereit:

```
🌐 HTTP:      http://<CT-IP>:8080
🔒 HTTPS:     https://<CT-IP>:8443     (lokales Zertifikat, siehe unten)
🆔 Container: 100 (xenkio)   Terminal: pct enter 100
```

Der Container bekommt automatisch die **nächste freie ID**, landet auf dem
**Thin-Pool** (falls vorhanden – nie auf der Host-Root-Platte) und startet nach
einem Host-Reboot selbst (`onboot=1`).

### Standardwerte

| Einstellung | Standard | Ändern mit |
|---|---|---|
| Container-Name | `xenkio` | `--hostname NAME` |
| CT-ID | nächste freie | `--id 123` |
| vCPU / RAM / Disk | 1 / 1024 MB / 4 GB | `--cores`, `--memory`, `--rootfs` |
| HTTP-Port | 8080 | `--port 9090` |
| HTTPS-Port | 8443 | `--https-port 9443` (`0` = aus) |
| Image-Tag | `latest` | `--version 1.1.0` |
| Storage | Thin-Pool → ZFS → LVM → dir | `--storage local-lvm` |

Alle Optionen: `… | bash -s -- --help`

## HTTPS und die lokale CA

Einige Werkzeuge brauchen einen **sicheren Kontext** im Browser:
`navigator.clipboard` (Kopieren in vielen Tools), Kamera/Mikrofon und der
Service-Worker funktionieren nur über HTTPS. Deshalb erzeugt der Installer im
Container eine kleine **eigene CA** und ein Server-Zertifikat für die aktuelle
Container-IP (`/etc/xenkio/tls/`).

- Beim ersten Aufruf von `https://<CT-IP>:8443` die Zertifikatswarnung bestätigen
  („Erweitert“ → „Weiter“), **oder**
- die CA einmal pro Gerät importieren:
  `http://<CT-IP>:8080/xenkio-ca.pem` herunterladen und als vertrauenswürdiges
  Root-Zertifikat installieren (Windows/macOS/iOS/Android: „Zertifikat
  installieren“). Danach ist die Seite ohne Warnung erreichbar, und PWA/Offline
  funktionieren.
- Ändert der Container seine IP (DHCP), erneuert `xenkio-tls-refresh` das
  Server-Zertifikat automatisch beim nächsten Dienststart – die CA bleibt gleich.

> Für alle Funktionen die **HTTPS-URL** verwenden. HTTP bleibt für den
> Schnelltest und als CA-Download aktiv.

## Was der Installer macht

1. Prüft Root-Rechte, `pct`/`pvesm`/`pveam`, wählt Architektur
   (amd64/arm64) und das passende Debian-Template, lädt es bei Bedarf.
2. Wählt den Storage (Thin-Pool bevorzugt) inkl. Platzprüfung.
3. Erzeugt den unprivilegierten Container mit fester ID, `onboot=1`,
   DHCP und Firewall-Regeln; startet ihn und prüft den Status (nicht nur den
   Exit-Code von `pct start`).
4. Prüft DNS im Container (drei Erfolge in Folge, sonst Fallback-Nameserver +
   dhclient-Hook).
5. Installiert im Container `curl jq nginx openssl` und zieht das Image über die
   Registry-API: Index → Plattform-Manifest → alle Schichten, **jede Schicht
   wird gegen ihren SHA256-Digest geprüft**; nur `usr/share/nginx/html` wird
   entpackt (Whiteout-Dateien werden übersprungen).
6. Legt einen eigenen Benutzer `xenkio` an, schreibt nginx-Konfiguration
   (clean URLs, Redirects alter Tool-Slugs, 404-Seite, gzip, Cache-Header,
   COOP/COEP nur für den Video-Kompressor), TLS-Skript und Logrotate.
7. Installiert die systemd-Unit `xenkio.service`:
   `Restart=always`, `After=network-online.target`, `ExecStartPre` prüft
   Zertifikat und Konfiguration, kein root, keine Capabilities.
8. Verifiziert selbst: Service aktiv, HTTP 200 auf `127.0.0.1`, Tool-Seite,
   Asset mit Content-Type, HTTPS mit der lokalen CA, Autostart-Flag.
9. Gibt URL, Container-ID, Root-Passwort und MAC-Adresse (für die
   DHCP-Reservierung im Router) aus.

Jeder Fehler wird mit **kompletter Fehlerkette** ausgegeben (Zeile, Befehl,
Exit-Code, letzte Logzeilen, Container-Diagnose). Für die volle Ablaufspur:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Xenkio-Proxmox/main/install/xenkio.sh)" --debug
```

## Verwalten

```bash
# Status (Service, Version, Update-Hinweis, Web-UI-Check)
… | bash -s -- --status

# Auf den neuesten Image-Stand aktualisieren (Vorversion bleibt als Rollback)
… | bash -s -- --update

# Reboot-Test: Container neu starten, Autostart + Web-UI beweisen
… | bash -s -- --reboot-test

# Deinstallieren (fragt nach; --yes überspringt die Frage)
… | bash -s -- --uninstall
```

Logs: `pct exec <ID> -- journalctl -u xenkio -f` ·
`pct exec <ID> -- tail -f /var/log/xenkio/error.log`

Rollback nach einem Update:

```bash
pct exec <ID> -- systemctl stop xenkio
pct exec <ID> -- bash -c 'rm -rf /opt/xenkio/app && mv /opt/xenkio/app.prev /opt/xenkio/app'
pct exec <ID> -- systemctl start xenkio   # danach die .prev-Sicherung wiederherstellen
```

## Gut zu wissen

- **Erster Aufruf einiger Tools online:** Der Video-Kompressor, PDF→Word, der
  Hintergrund-Entferner und Sprache→Text laden Modelle bzw. Code beim ersten
  Einsatz aus dem Internet (WASM/Modelle, teils von CDN). Die eigenen Dateien
  bleiben dabei im Browser und werden nicht hochgeladen.
- **Externe Dienste:** DNS-Lookup, „My IP“, Link-Kürzer und Speedtest fragen
  bewusst öffentliche Dienste – das ist die Funktion des jeweiligen Tools.
- **Kein Router-Portforwarding:** Xenkio ist für das Heim-/Firmennetz gedacht,
  nicht für das offene Internet.
- **Ressourcen:** Der Container liefert nur statische Dateien. 1 vCPU / 1 GB RAM
  reichen; 4 GB Disk decken Basis + Export (~65 MB) mit Reserve ab.
- **Upstream:** <https://github.com/irham3/xenkio> (AGPL-3.0). Dieses Repository
  enthält nur den Installer; das Image wird unverändert ausgeliefert.

## Entwicklung / Tests

```bash
bash -n install/xenkio.sh        # Syntax
shellcheck -S style install/xenkio.sh
bash harness/run.sh              # 140+ Fälle gegen gemockte Proxmox-Umgebung
bash harness/run.sh --ui         # zusätzlich Headless-Browser-Check
bash harness/run.sh --real-layers /pfad/zu/schichten   # echte Image-Schichten
```

Der Harness braucht ein echtes nginx-Binary (Debian-Paket, entpackt) und curl;
Details stehen im Kopf von `harness/run.sh`.

## Lizenz

Installer und Harness: MIT (siehe [LICENSE](LICENSE)).
Xenkio selbst: **AGPL-3.0** – Copyright der Xenkio-Autor:innen,
<https://github.com/irham3/xenkio>.
