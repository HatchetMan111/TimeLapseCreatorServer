# ⏱️ Timelapse Creator – Proxmox-Installer

Ein-Klick-Installer für [Timelapse Creator](https://github.com/ryang3d/Timelapse-Creator) (MIT)
auf Proxmox VE – im Stil der [Proxmox VE Community Scripts](https://community-scripts.org/).

**Timelapse Creator** verwandelt Kamera-Streams, Fotos und Videos in Timelapse-Videos:
RTSP-/HTTP-/RTMP-Streams, USB-Kameras/Capture-Cards, Foto- und Video-Upload,
Netzwerk-Import, MQTT-Trigger, **Frigate Historical Scraper** (Frigate-NVR-Aufnahmen
in Intervallen extrahieren) und Frigate-Kamera-Erkennung – mit Web-UI, Session-
Verwaltung, Speicher-Statistiken und Ausgabe als MP4 oder GIF.

## Installation (Einzeiler, auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TimeLapseCreatorServer/main/install/timelapse-creator.sh)"
```

Das Script:

- erstellt einen **unprivilegierten LXC** (Default: 2 vCPU, 4 GB RAM, 16 GB Disk,
  Debian 13 bevorzugt, `nesting=1 keyctl=1`, `onboot=1`, Hostname `timelapse-creator`,
  nächste freie CT-ID ab 200). Das Template wird **arch-bewusst** gewählt
  (amd64/arm64) und der Container-Start aktiv verifiziert (`pct create --start`
  meldet einen gescheiterten Spawn nicht über den Exit-Code).
- installiert Docker CE + Compose und startet die **offiziellen GHCR-Images**
  (kein Build im CT): `ghcr.io/ryang3d/timelapse-creator-backend:<tag>` und
  `ghcr.io/ryang3d/timelapse-creator-frontend:<tag>` – gepinnt auf das neueste
  GitHub-Release (Fallback `v1.1.0`, per `--version` überschreibbar).
- richtet den Stack gehärtet ein: Web-UI auf **Host-Port 3011 → Container 80**
  (nginx proxyt `/api`, `/ws`, `/snapshots`, `/videos`), Backend-API auf
  **Host-Port 3001**. Port 3002 (WebSocket) bleibt intern – die UI nutzt
  same-origin `/ws`. Beide Services mit `restart: unless-stopped` und
  Backend-Healthcheck (`/health`, Node-Fetch), Frontend startet erst bei
  `service_healthy`.
- legt die Daten als Bind-Mounts unter `/opt/timelapse-creator/data/` ab:
  `snapshots/`, `videos/`, `db/` (SQLite), `photo-import/`. Updates erhalten sie.
- erzeugt `/opt/timelapse-creator/.env` (chmod 600) für optionale Einstellungen:
  `MQTT_*`, `FRIGATE_*`, `IMPORT_PARENT_PATH`, `VIDEO_UPLOAD_LIMIT_MB`.
- **CPU-Patch**: patcht `server.js` vom selben Release-Tag auf Software-Decoding +
  `libx264` (siehe unten), read-only als `/app/server.js` gemountet.
- richtet **systemd** ein (`timelapse-creator.service`, `Restart=always`) →
  reboot-sicher.
- verifiziert: Service aktiv, Compose-Services oben (backend, frontend),
  Web-UI antwortet, Backend-Health 200, Erreichbarkeit vom Host.

Am Ende bekommst du die URLs:

- **Web-UI:** `http://<LXC-IP>:3011`
- **API/Health:** `http://<LXC-IP>:3001/health`

### Optionen (hinter dem schließenden Anführungszeichen anhängen)

```bash
... " --id 215 --memory 4096 --port 3011 --api-port 3001
... " --ip 192.168.1.50/24 --gateway 192.168.1.1     # statische IP
... " --version v1.1.0                               # Image-Tag pinnen
... " --no-cpu-patch                                 # Original-Image (nur mit NVIDIA/CUDA)
... " --force                                        # bestehenden CT neu aufsetzen
```

Weitere Optionen: `--hostname`, `--storage`, `--rootfs`, `--cores`, `--swap`,
`--bridge`, `--password`, `--sshkey`, `--yes`, `--update`, `--uninstall`,
`--status`, `--debug`, `--help`.

### Nach dem Paste

1. Abfragen (bzw. Defaults im `--yes`-Modus) → Template-Download (falls nötig) →
   Container-Erstellung → IP/DNS-Prüfung.
2. In-Container: Docker CE installieren, Images ziehen, CPU-Patch anwenden,
   `.env` + Compose schreiben, Stack starten, systemd aktivieren.
3. Verifikation (Service, Compose-Services, Web-UI, Backend-Health, Host-Check)
   → Zusammenfassung mit URL, Ports, CTID, Root-Passwort und Update-Befehl.
4. `http://<LXC-IP>:3011` öffnen und loslegen (Foto-Upload, Video-Upload,
   RTSP-Stream, MQTT-Trigger, Frigate-Scraper …).

## ⚠️ CPU-Patch (upstream v1.1.0: CUDA/NVENC hart verdrahtet)

Upstream v1.1.0 nutzt in `backend/server.js` für **Nicht-Scraper-Sessions**
(Snapshot-Capture von RTSP/USB/HTTP/RTMP/Screen, Foto-/Video-Upload, MQTT) hart
`-hwaccel cuda` und `h264_nvenc` – ohne NVIDIA-GPU scheitert ffmpeg mit
„Cannot load libcuda.so.1“. Der README behauptet zwar einen Software-Fallback,
im Code existiert er nur für den Frigate-Scraper.

Der Installer behebt das beim Setup transparent:

- lädt `backend/server.js` vom **exakt selben Release-Tag** wie das Image,
- ersetzt die 6 CUDA/NVENC-Muster durch Software-Decoding (ohne `-hwaccel cuda`)
  und `libx264` (`-crf 23` statt `-cq 23`),
- prüft die Datei mit `node --check` **im gepullten Backend-Image**,
- blendet sie read-only als `/app/server.js` ein; das Original-Image bleibt
  unverändert. Schlägt Download/Patch/Prüfung fehl → Warnung, Original-Image
  bleibt aktiv (dann sind Snapshot/Rendering ohne GPU eingeschränkt).

Abschalten: `--no-cpu-patch` (bzw. `--cpu-patch` zum Erzwingen). `--status`
zeigt, ob der Patch aktiv ist. Bei einem neuen Release wird der Patch beim
`--update` gegen die neue `server.js` gesetzt – falls upstream das Problem selbst
löst, erkennt das Script das („Kein CUDA-Code – kein Patch nötig“).

## Konfiguration (`.env`)

```dotenv
# /opt/timelapse-creator/.env (chmod 600) – vom Installer verwaltet, MQTT/Frigate frei editierbar
APP_VERSION=v1.1.0
UI_PORT=3011
API_PORT=3001
CPU_PATCH=1
IMPORT_PARENT_PATH=/mnt/photo_import
VIDEO_UPLOAD_LIMIT_MB=500
MQTT_BROKER_URL=
MQTT_PORT=
MQTT_USERNAME=
MQTT_PASSWORD=
FRIGATE_API_URL=
FRIGATE_RTSP_HOST=
FRIGATE_API_TOKEN=
```

- **MQTT-Trigger:** Broker-URL/Topic in der UI konfigurieren; die Broker-Zugangsdaten
  können aus `.env` als Default kommen.
- **Frigate:** `FRIGATE_API_URL=http://<frigate-host>:5000` (interner Port, kein
  Token) bzw. `http://<frigate-host>:8971` + `FRIGATE_API_TOKEN` (öffentlicher
  Port); `FRIGATE_RTSP_HOST=<frigate-host>:8554` für RTSP-Restreams.
- **Netzlaufwerk für Foto-Import:** zusätzlichen Host-Ordner per
  `/opt/timelapse-creator/docker-compose.override.yml` (wird von Compose
  automatisch geladen) unter `/mnt/photo_import/<name>` einbinden:

  ```yaml
  services:
    backend:
      volumes:
        - /mnt/fotos:/mnt/photo_import/fotos:ro
  ```

- Nach `.env`-Änderungen: `... " --update` (oder im CT
  `cd /opt/timelapse-creator && docker compose up -d`).

## Update / Status / Deinstall

```bash
... " --status                 # Service, Stack, Version, Ports, Patch, URLs
... " --update                 # neuestes Release: Images ziehen, Patch neu, Stack neu
... " --update --version v1.1.0
... " --uninstall --yes        # CT stoppen + löschen (ALLE Daten weg!)
```

`--update` erhält `/opt/timelapse-creator/data/` und die `.env` (inkl. MQTT/
Frigate-Werte und benutzerdefinierter Ports). Die Compose-Datei wird neu erzeugt;
eigene Ergänzungen gehören in `docker-compose.override.yml`.

Manuell aufräumen: `pct stop <CTID> && pct destroy <CTID> --purge`.

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| leicht (ein paar Foto-/Video-Uploads, wenig Traffic) | 1 | 2048 MB | 8–12 GB |
| **Default** (Node-Backend + ffmpeg-Spitzen, RTSP/Scraper) | **2** | **4096 MB** | **16 GB** |
| viel/viele Sessions, 4K-Kameras, langer Scrape | 4 | 4096–8192 MB | 32 GB+ |

Snapshots, Videos und die SQLite-DB wachsen mit der Nutzung; Speicher-Quotas und
automatische Bereinigung lassen sich in der UI verwalten.

## Bekannte Stolpersteine

| Thema | Problem | Lösung |
|---|---|---|
| CUDA/NVENC | Upstream v1.1.0 verdrahtet NVIDIA hart für Snapshots + MP4-Rendering | CPU-Patch ist Default (siehe oben); GPU-Betrieb nur mit NVIDIA-Passthrough + `--no-cpu-patch` |
| USB-Kameras / Capture-Cards / Screen Capture | brauchen `/dev/video*` bzw. X11-Socket; im unprivilegierten LXC nicht sichtbar | Geräte auf dem PVE-Host durchreichen (`pct set <ID> -dev0 /dev/video0` o. ä., ggf. privilegiert) – Standard-Setup deckt RTSP/HTTP/RTMP/Uploads/MQTT/Frigate ab |
| VAAPI (Frigate-Scraper) | nutzt Intel-HW-Beschleunigung nur mit `/dev/dri/renderD128` | optional `/dev/dri` durchreichen; sonst Software `libx264` |
| Frigate-Netzwerk | Stack läuft im eigenen Docker-Bridge-Netz, `http://frigate:5000` ist nicht auflösbar | LAN-IP/Hostname von Frigate in `.env` eintragen (`FRIGATE_API_URL`, `FRIGATE_RTSP_HOST`) |
| Netzwerk-Foto-Import | App sieht nur `/mnt/photo_import` im Container | Host-Pfade per `docker-compose.override.yml` dorthin mounten (siehe oben) |
| WebSocket | Port 3002 nicht veröffentlicht | Absicht: UI nutzt same-origin `/ws` über nginx; nur bei eigenem Frontend-Hosting `REACT_APP_WS_URL` setzen |
| DHCP | CT-IP kann sich ändern | DHCP-Reservierung im Router oder Installation mit `--ip` |
| Docker in LXC | braucht `nesting=1,keyctl=1` | setzt der Installer automatisch |

## Sicherheit

- Vor dem Lauf **Backup/Snapshot** der PVE-Konfiguration bzw. bestehender CTs/VMs
  anlegen (`vzdump`).
- Der LXC läuft **unprivilegiert** (Default). Ports nur im LAN erreichbar machen,
  keine Portfreigabe ins Internet – die Web-UI hat keine eigene Authentifizierung.
- Root-Passwort wird am Ende einmal angezeigt; danach ändern bzw. SSH-Key nutzen.
- `.env` ist `chmod 600`; Secrets nicht in Logs/History veröffentlichen.

## Tests

```bash
bash -n install/timelapse-creator.sh && shellcheck -S warning install/timelapse-creator.sh
bash harness/run.sh     # Mock-Harness: 233 Assertions, End-to-End gegen gemocktes pct/Docker
```

Der Mock-Harness deckt ab: Argument-Validierung, `$0`-Fallback (`bash -c`),
Template-/Arch-Wahl, Start-Verifikation, DNS-Fallback, Bootstrap auf nacktem
Debian, Compose/`.env`/systemd-Unit, CPU-Patch (inkl. Fehlerfälle), Version-
Auflösung, Update (inkl. `.env`-Erhalt, gestoppter CT, Port-Erhalt), Uninstall
und Status.

**Live verifiziert (2026-12-17, Proxmox VE 9.1.1, Debian-13-LXC, amd64):**

- Installation per Einzeiler von GitHub: CT erstellt, Debian-13-amd64-Template
  arch-bewusst gewählt (arm64-Decoy im Cache ignoriert), Docker CE + Images
  gezogen, CPU-Patch aktiv, Stack healthy, systemd enabled.
- `--status`: Service aktiv, Compose-Services laufen, CPU-Patch aktiv,
  Web-UI HTTP 200, API-Health HTTP 200 (auch vom Host/LAN erreichbar).
- **Ende-zu-Ende ohne GPU:** 3 Test-JPEGs per `/api/upload-photos` hochgeladen,
  per `/api/generate-timelapse` als MP4 gerendert (H.264, libx264 via
  CPU-Patch) → Download HTTP 200, `ffprobe` sauber (3 Frames, 320×240).
- `--update` über den GitHub-Einzeiler: Images geprüft, Patch neu gesetzt,
  Verifikation grün, `.env` + Daten erhalten.
- **Reboot-Test:** `pct reboot` → Container kommt mit `onboot=1` hoch,
  systemd-Service aktiv, Web-UI und Health wieder HTTP 200.
- Einschränkung: Getestet mit amd64/host `10.120.1.11`; arm64-Hosts und
  NVIDIA-GPU-Passthrough (`--no-cpu-patch`) sind nicht live getestet.
