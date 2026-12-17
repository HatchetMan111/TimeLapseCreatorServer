#!/usr/bin/env bash
# =============================================================================
#  ⏱️ Timelapse Creator – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/TimelapseCreator-Proxmox
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Timelapse Creator (https://github.com/ryang3d/Timelapse-Creator, MIT):
#  RTSP-/HTTP-/RTMP-/MQTT-Kameras, Foto-/Video-Upload, Netzwerk-Import und
#  Frigate-Historical-Scraper → Timelapse als MP4 oder GIF, mit Web-UI.
#  Nach dem Vorbild der Proxmox VE Community Scripts.
#
#  Architektur im Container: Docker CE + die 2 offiziellen GHCR-Images
#  (timelapse-creator-backend + timelapse-creator-frontend, gepinnte Version)
#  in einer Compose-Datei. KEIN Build im CT. Die Web-UI (Default 3011) und die
#  Backend-API (Default 3001) sind im LAN erreichbar; der WebSocket läuft
#  same-origin über /ws durch das Frontend-nginx (Port 3002 bleibt intern).
#  Daten (Snapshots, Videos, SQLite-DB, Foto-Import) liegen als Bind-Mounts
#  unter /opt/timelapse-creator/data – Updates erhalten sie.
#
#  ⚠️ CPU-PATCH (upstream v1.1.0): server.js nutzt für Decoding/Encoding hart
#  CUDA/NVENC. Ohne NVIDIA-GPU (Normalfall im LXC) schlagen Snapshots und
#  MP4-Rendering fehl. Der Installer patcht server.js deshalb beim Setup
#  (offizielle Datei vom selben Release-Tag, per Bind-Mount eingeblendet) auf
#  Software-Decoding + libx264. Abschalten: --no-cpu-patch.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TimelapseCreator-Proxmox/main/install/timelapse-creator.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 215 --memory 4096 --port 3011 --api-port 3001
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="timelapse-creator"
UPSTREAM_OWNER="ryang3d"
UPSTREAM_REPO="Timelapse-Creator"
FALLBACK_VERSION="v1.1.0"       # Fallback, falls die GitHub-Release-API nicht erreichbar ist
APP_VERSION=""                   # leer = neuestes Release von GitHub (Fallback: FALLBACK_VERSION)
VERSION_ARG=""                   # --version überschreibt die Auflösung
APP_DIR="/opt/timelapse-creator"
CT_ID=""                         # leer = nächste freie ID ab ID_SCAN_START
ID_SCAN_START=200
CT_HOSTNAME="timelapse-creator"
CT_STORAGE="local-lvm"
CT_ROOTFS=16                     # GB – Docker-Images (~1 GB) + Snapshots/Videos (ffmpeg braucht Platz)
CT_CORES=2
CT_MEMORY=4096                   # MB – Node-Backend + ffmpeg-Transcoding-Spitzen
CT_SWAP=1024                     # MB Puffer für Pull/ffmpeg-Spitzen
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""                    # nur bei statischer IP nötig, z. B. 192.168.1.1
CT_PASSWORD=""                   # leer = automatisch generieren
CT_SSHKEY=""                     # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""
UI_PORT=""                       # Web-UI (Host-Port) – Default 3011 (upstream)
API_PORT=""                      # Backend-API (Host-Port) – Default 3001 (upstream)
UI_PORT_DEFAULT=3011
API_PORT_DEFAULT=3001
CPU_PATCH=""                     # leer = Install: 1 / Update: Wert aus .env; --no-cpu-patch → 0
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TimelapseCreator-Proxmox/main/install/timelapse-creator.sh)"'

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden ─────────────────────────────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Logs (Setup + Docker):"
        pct exec "$CT_ID" -- sh -c '
            tail -n 40 /var/log/timelapse-creator-setup.log 2>/dev/null
            echo "--- docker compose ps -a ---"
            docker compose --project-directory /opt/timelapse-creator ps -a 2>/dev/null || true
            echo "--- docker compose logs (letzte 25 Zeilen) ---"
            docker compose --project-directory /opt/timelapse-creator logs --tail 25 2>/dev/null || true
            echo "--- journalctl -u timelapse-creator ---"
            journalctl -u timelapse-creator --no-pager 2>/dev/null | tail -n 10 || true
            journalctl -u docker --no-pager 2>/dev/null | tail -n 10 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus ────────────────────────────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    local id="$ID_SCAN_START"
    while pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; do
        id=$((id + 1))
    done
    echo "$id"
}

find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

get_ct_ip() {
    local ct_id="$1"
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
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
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts get.docker.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    local ct_id="$1"
    local state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    state="${state#status: }"
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

ct_env_get() {
    # Wert eines Keys aus /opt/timelapse-creator/.env im Container (leer, wenn fehlt)
    local ct_id="$1" key="$2"
    pct exec "$ct_id" -- sed -n "s/^${key}=//p" "${APP_DIR}/.env" 2>/dev/null | head -1 || true
}

resolve_app_version() {
    # $1 = Fallback-Version (Install: FALLBACK_VERSION, Update: bestehende .env-Version)
    local fallback="${1:-$FALLBACK_VERSION}" latest=""
    if [[ -n "$VERSION_ARG" ]]; then
        APP_VERSION="$VERSION_ARG"
        ok "Version (fest vorgegeben): ${APP_VERSION}"
        return 0
    fi
    latest=$(curl -fsSL --max-time 15 \
        "https://api.github.com/repos/${UPSTREAM_OWNER}/${UPSTREAM_REPO}/releases/latest" 2>/dev/null \
        | grep -m1 -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' \
        | sed 's/.*"\([^"]*\)"$/\1/' || true)
    if [[ -n "$latest" && "$latest" =~ ^[0-9A-Za-z._-]+$ ]]; then
        APP_VERSION="$latest"
        ok "Aktuelle Upstream-Version: ${APP_VERSION}"
    elif [[ -n "$fallback" && "$fallback" =~ ^[0-9A-Za-z._-]+$ ]]; then
        APP_VERSION="$fallback"
        warn "Release-API nicht erreichbar – nutze Fallback-Pin ${APP_VERSION}"
    else
        APP_VERSION="$FALLBACK_VERSION"
        warn "Release-API nicht erreichbar – nutze Fallback-Pin ${APP_VERSION}"
    fi
}

validate_ports() {
    if ! [[ "$UI_PORT" =~ ^[0-9]+$ ]] || [[ "$UI_PORT" -lt 1 || "$UI_PORT" -gt 65535 ]]; then
        die "Ungültiger Port: '$UI_PORT' (1–65535 erwartet, z. B. --port 3011)"
    fi
    if ! [[ "$API_PORT" =~ ^[0-9]+$ ]] || [[ "$API_PORT" -lt 1 || "$API_PORT" -gt 65535 ]]; then
        die "Ungültiger API-Port: '$API_PORT' (1–65535 erwartet, z. B. --api-port 3001)"
    fi
    if [[ "$API_PORT" == "$UI_PORT" ]]; then
        die "Web-UI-Port und API-Port dürfen nicht identisch sein ($UI_PORT).\n  Timelapse Creator braucht zwei Ports: Web-UI (3011) + Backend-API (3001)."
    fi
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): `bash -c "$(wget -qLO - URL)" --id 5` belegt das ERSTE
    # Argument nach dem Script-String mit $0, nicht $1 – die Option würde
    # still geschluckt. Fallback: startet $0 mit "-", ist es eine Option.
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --id)              CT_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)        CT_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)         CT_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --rootfs)          CT_ROOTFS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)           CT_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)          CT_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --swap)            CT_SWAP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)          CT_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)              CT_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)         CT_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --password)        CT_PASSWORD="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --sshkey)          CT_SSHKEY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)            UI_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --api-port)        API_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --version)         VERSION_ARG="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-cpu-patch)    CPU_PATCH=0; i=$((i+1)) ;;
            --cpu-patch)       CPU_PATCH=1; i=$((i+1)) ;;
            --force)           FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)          ASSUME_YES=true; i=$((i+1)) ;;
            --update)          UPDATE=true; i=$((i+1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i+1)) ;;
            --status)          STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)           set -x; i=$((i+1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
    # Ports hart validieren, wenn per CLI gesetzt – sie landen direkt in der Compose-Config.
    if [[ -n "$UI_PORT" ]] && { ! [[ "$UI_PORT" =~ ^[0-9]+$ ]] || [[ "$UI_PORT" -lt 1 || "$UI_PORT" -gt 65535 ]]; }; then
        die "Ungültiger Port: '$UI_PORT' (1–65535 erwartet, z. B. --port 3011)"
    fi
    if [[ -n "$API_PORT" ]] && { ! [[ "$API_PORT" =~ ^[0-9]+$ ]] || [[ "$API_PORT" -lt 1 || "$API_PORT" -gt 65535 ]]; }; then
        die "Ungültiger API-Port: '$API_PORT' (1–65535 erwartet, z. B. --api-port 3001)"
    fi
    if [[ -n "$UI_PORT" && -n "$API_PORT" && "$UI_PORT" == "$API_PORT" ]]; then
        die "Web-UI-Port und API-Port dürfen nicht identisch sein ($UI_PORT).\n  Timelapse Creator braucht zwei Ports: Web-UI (3011) + Backend-API (3001)."
    fi
    if [[ -n "$VERSION_ARG" ]] && ! [[ "$VERSION_ARG" =~ ^[0-9A-Za-z._-]+$ ]]; then
        die "Ungültige Versions-Pin-Angabe: '$VERSION_ARG' (erwartet z. B. v1.1.0)"
    fi
}

print_help() {
    cat <<'EOF'
⏱️  Timelapse Creator – Proxmox-Installer (ryang3d/Timelapse-Creator)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TimelapseCreator-Proxmox/main/install/timelapse-creator.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 215):
  --id ID            Container-ID (Default: nächste freie ab 200)
  --hostname NAME    Container-Hostname (Default: timelapse-creator)
  --storage NAME     Storage für rootfs (Default: local-lvm)
  --rootfs GB        Disk-Größe (Default: 16 – Docker-Images + Snapshots/Videos)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM (Default: 4096 – Node-Backend + ffmpeg-Spitzen)
  --swap MB          Swap (Default: 1024)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort (Default: automatisch generiert)
  --sshkey PFAD      Public-Key-Datei oder URL – ssh-key-Login als root im CT
  --port PORT        Web-UI-Port (Default: 3011 – upstream Frontend-Port)
  --api-port PORT    Backend-API-Port (Default: 3001 – upstream Backend-Port)
  --version TAG      Image-Tag überschreiben (Default: neuestes GitHub-Release,
                     Fallback v1.1.0)
  --no-cpu-patch     CPU-Patch AUS: Original-Image ohne Software-Fallback
                     (nur mit NVIDIA-GPU/CUDA sinnvoll)
  --cpu-patch        CPU-Patch AN (Default)
  --force            Vorhandenen Container mit gleichem Hostname löschen und neu anlegen
  --yes / -y         Rückfragen überspringen
  --update           Timelapse Creator im bestehenden Container aktualisieren
                     (.env + Daten bleiben erhalten)
  --uninstall        Container stoppen und löschen (ALLE Daten gehen verloren!)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# ACHTUNG: QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle Werte (Version, Ports, CPU-Patch, DNS) kommen als Umgebungsvariablen via
# `pct exec -- env …` in den Container.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Timelapse Creator In-Container-Setup (idempotent – safe für Update & Re-Run)
# Variablen via env: APP_DIR, APP_VERSION, UI_PORT, API_PORT, CPU_PATCH, HOST_DNS
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

err(){ echo "✘ $1" >&2; }
ok(){ echo "✔ $1"; }
warn(){ echo "⚠ $1"; }
die(){ err "$1"; exit 1; }

: "${APP_DIR:?APP_DIR fehlt (env)}"
: "${APP_VERSION:?APP_VERSION fehlt (env)}"
: "${UI_PORT:?UI_PORT fehlt (env)}"
: "${API_PORT:?API_PORT fehlt (env)}"
CPU_PATCH="${CPU_PATCH:-1}"
BACKEND_IMAGE="ghcr.io/ryang3d/timelapse-creator-backend:${APP_VERSION}"
FRONTEND_IMAGE="ghcr.io/ryang3d/timelapse-creator-frontend:${APP_VERSION}"

echo ">>> DNS festschreiben (DHCP-DNS des Netzes ist unzuverlässig) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# Timelapse Creator: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
printf 'domain home.arpa\nsearch home.arpa\nnameserver %s\nnameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 9.9.9.9\noptions timeout:8 attempts:3 rotate\n' "${HOST_DNS:-1.1.1.1}" > /etc/resolv.conf
chmod 0644 /etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/hostname 2>/dev/null || true

echo ">>> apt-Sandbox prüfen (Grube: _apt kann im unprivilegierten LXC nicht resolven) ..."
APT_OPTS=(-o Acquire::Retries=3)
if command -v runuser >/dev/null 2>&1 && id _apt >/dev/null 2>&1; then
    if ! runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
        echo "    _apt kann nicht auflösen – korrigiere Dateirechte ..."
        chmod 0644 /etc/resolv.conf /etc/hosts /etc/nsswitch.conf 2>/dev/null || true
        if runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
            ok "Benutzer _apt löst jetzt auf (Rechte korrigiert)"
        else
            echo "    _apt löst weiterhin nicht – apt-Methoden laufen als root (APT::Sandbox::User=root)"
            APT_OPTS+=(-o APT::Sandbox::User=root)
            mkdir -p /etc/apt/apt.conf.d
            printf 'APT::Sandbox::User "root";\n' > /etc/apt/apt.conf.d/99timelapse-creator-sandbox
        fi
    else
        ok "apt-Sandbox (_apt) resolvt korrekt"
    fi
fi

echo ">>> curl sicherstellen (nacktes Debian-Template hat KEIN curl) ..."
if ! command -v curl >/dev/null 2>&1; then
    apt-get "${APT_OPTS[@]}" update -qq
    apt-get "${APT_OPTS[@]}" install -y -qq curl ca-certificates >/dev/null
fi

echo ">>> Docker installieren / prüfen ..."
if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL --retry 3 "https://get.docker.com" -o /tmp/get-docker.sh
    sh /tmp/get-docker.sh >/dev/null 2>&1 || sh /tmp/get-docker.sh
else
    echo "    Docker bereits vorhanden: $(docker --version 2>/dev/null || echo 'unbekannt')"
fi
if ! docker compose version >/dev/null 2>&1; then
    die "docker compose (v2-Plugin) fehlt – get.docker.com hätte es installieren müssen.\n  Debug: docker --version; ls /usr/libexec/docker/cli-plugins/"
fi
systemctl enable docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
    systemctl start docker
    for _ in $(seq 1 30); do
        if docker info >/dev/null 2>&1; then break; fi
        sleep 1
    done
    docker info >/dev/null 2>&1 || die "Docker-Daemon startet nicht.\n  Debug: journalctl -u docker -e"
fi

mkdir -p "$APP_DIR/data/snapshots" "$APP_DIR/data/videos" "$APP_DIR/data/db" "$APP_DIR/data/photo-import" "$APP_DIR/patches"

# ── .env: idempotent, bestehende Nutzerwerte bleiben erhalten ──────────────
dotenv_get() {
    local key=$1 line
    [[ -f "$APP_DIR/.env" ]] || { return 0; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$key"=*) printf '%s' "${line#*=}"; return 0 ;;
        esac
    done < "$APP_DIR/.env"
    return 0
}
dotenv_set() {
    local key=$1 value=$2 tmp="$APP_DIR/.env.tmp.$$" line updated=false
    if [[ -f "$APP_DIR/.env" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                "$key"=*) printf '%s=%s\n' "$key" "$value"; updated=true ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < "$APP_DIR/.env" > "$tmp"
        if [[ "$updated" != "true" ]]; then
            printf '%s=%s\n' "$key" "$value" >> "$tmp"
        fi
    else
        printf '%s=%s\n' "$key" "$value" > "$tmp"
    fi
    mv -f "$tmp" "$APP_DIR/.env"
}

echo ">>> .env erzeugen/prüfen ..."
if [[ ! -f "$APP_DIR/.env" ]]; then
    cat > "$APP_DIR/.env" <<'ENVEOF'
# Timelapse Creator – Konfiguration (vom Installer verwaltet, chmod 600)
# App-Version + Ports + CPU-Patch setzt der Installer bei --update selbst.

# MQTT-Trigger (optional)
MQTT_BROKER_URL=
MQTT_PORT=
MQTT_USERNAME=
MQTT_PASSWORD=

# Frigate-Integration (optional)
FRIGATE_API_URL=
FRIGATE_RTSP_HOST=
FRIGATE_API_TOKEN=

# Netzwerk-Foto-Import (Container-Pfad; Host-Ordner per docker-compose.override.yml mounten)
IMPORT_PARENT_PATH=/mnt/photo_import

# Max. Video-Upload-Größe in MB (Default: 500)
VIDEO_UPLOAD_LIMIT_MB=500
ENVEOF
fi
dotenv_set APP_VERSION "$APP_VERSION"
dotenv_set UI_PORT "$UI_PORT"
dotenv_set API_PORT "$API_PORT"
dotenv_set CPU_PATCH "$CPU_PATCH"
[[ -n "$(dotenv_get IMPORT_PARENT_PATH)" ]] || dotenv_set IMPORT_PARENT_PATH "/mnt/photo_import"
[[ -n "$(dotenv_get VIDEO_UPLOAD_LIMIT_MB)" ]] || dotenv_set VIDEO_UPLOAD_LIMIT_MB "500"
for key in MQTT_BROKER_URL MQTT_PORT MQTT_USERNAME MQTT_PASSWORD \
           FRIGATE_API_URL FRIGATE_RTSP_HOST FRIGATE_API_TOKEN; do
    if ! grep -q "^${key}=" "$APP_DIR/.env"; then
        printf '%s=\n' "$key" >> "$APP_DIR/.env"
    fi
done
chmod 600 "$APP_DIR/.env"

# ── Compose-Datei schreiben (offizielles Layout, gepinnt, gehärtet) ─────────
write_compose() {
    local with_patch="${1:-0}"
    cat > "$APP_DIR/docker-compose.yaml" <<COMPEOF
name: timelapse-creator

services:
  backend:
    image: ${BACKEND_IMAGE}
    restart: unless-stopped
    environment:
      NODE_ENV: production
      PORT: "3001"
      WS_PORT: "3002"
      APP_VERSION: "${APP_VERSION}"
      IMPORT_PARENT_PATH: /mnt/photo_import
      VIDEO_UPLOAD_LIMIT_MB: \${VIDEO_UPLOAD_LIMIT_MB:-500}
      MQTT_BROKER_URL: \${MQTT_BROKER_URL:-}
      MQTT_PORT: \${MQTT_PORT:-}
      MQTT_USERNAME: \${MQTT_USERNAME:-}
      MQTT_PASSWORD: \${MQTT_PASSWORD:-}
      FRIGATE_API_URL: \${FRIGATE_API_URL:-}
      FRIGATE_RTSP_HOST: \${FRIGATE_RTSP_HOST:-}
      FRIGATE_API_TOKEN: \${FRIGATE_API_TOKEN:-}
    volumes:
      - ./data/snapshots:/app/snapshots
      - ./data/videos:/app/videos
      - ./data/db:/app/data
      - ./data/photo-import:/mnt/photo_import
COMPEOF
    if [[ "$with_patch" == "1" ]]; then
        printf '      - ./patches/server.js:/app/server.js:ro\n' >> "$APP_DIR/docker-compose.yaml"
    fi
    cat >> "$APP_DIR/docker-compose.yaml" <<COMPEOF
    ports:
      - "${API_PORT}:3001"
    healthcheck:
      test:
        - CMD
        - node
        - -e
        - "fetch('http://127.0.0.1:3001/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 20s
    networks:
      - timelapse

  frontend:
    image: ${FRONTEND_IMAGE}
    restart: unless-stopped
    depends_on:
      backend:
        condition: service_healthy
    ports:
      - "${UI_PORT}:80"
    networks:
      - timelapse

networks:
  timelapse:
    driver: bridge
COMPEOF
}

# ── CPU-Patch: CUDA/NVENC → Software (libx264, Decoding ohne hwaccel) ───────
# Upstream v1.1.0 nutzt für ALLE Nicht-Scraper-Sessions hart '-hwaccel cuda'
# und h264_nvenc (Snapshot-Capture + Rendering). Ohne NVIDIA-GPU scheitert
# ffmpeg mit "Cannot load libcuda.so.1". Wir holen server.js vom selben
# Release-Tag, patchen die 6 bekannten Muster und blenden die Datei read-only
# ein (/app/server.js). Schlägt irgendetwas fehl: Original-Image bleibt aktiv.
prepare_cpu_patch() {
    local orig="$APP_DIR/patches/server.js.orig"
    local patched="$APP_DIR/patches/server.js"
    rm -f "$patched"
    if [[ "$CPU_PATCH" != "1" ]]; then
        echo "    CPU-Patch deaktiviert (--no-cpu-patch)"
        return 0
    fi
    local raw_url="https://raw.githubusercontent.com/ryang3d/Timelapse-Creator/${APP_VERSION}/backend/server.js"
    if ! curl -fsSL --retry 3 --max-time 30 "$raw_url" -o "$orig"; then
        rm -f "$orig"
        warn "server.js für CPU-Patch nicht ladbar – Original-Image bleibt aktiv (CUDA-only!)."
        return 0
    fi
    if ! grep -qE "hwaccel.*cuda|h264_nvenc" "$orig"; then
        rm -f "$orig"
        echo "    Kein CUDA-Code in server.js – kein Patch nötig."
        return 0
    fi
    cp "$orig" "$patched"
    sed -i \
        -e "s/\['-hwaccel', 'cuda'\]/[]/g" \
        -e "s/'-hwaccel', 'cuda', //g" \
        -e "s/'-hwaccel cuda', //g" \
        -e "s/-hwaccel cuda //g" \
        -e "s/'h264_nvenc'/'libx264'/g" \
        -e "s/'-cq', '23'/'-crf', '23'/g" \
        "$patched"
    if grep -qE "hwaccel.*cuda|h264_nvenc" "$patched"; then
        rm -f "$patched"
        warn "CPU-Patch unvollständig – Original-Image bleibt aktiv (CUDA-only!)."
        return 0
    fi
    # Syntax-Check mit node aus dem gerade gepullten Image
    if docker run --rm -v "$patched:/check/server.js:ro" --entrypoint node "$BACKEND_IMAGE" --check /check/server.js >/dev/null 2>&1; then
        ok "CPU-Patch aktiv (CUDA/NVENC → Software libx264, Decoding ohne hwaccel)"
    else
        rm -f "$patched"
        warn "CPU-Patch-Prüfung fehlgeschlagen – Original-Image bleibt aktiv (CUDA-only!)."
    fi
}

echo ">>> systemd-Unit 'timelapse-creator' schreiben (Restart=always) ..."
cat > /etc/systemd/system/timelapse-creator.service <<'UNITEOF'
[Unit]
Description=Timelapse Creator (docker compose)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=simple
WorkingDirectory=/opt/timelapse-creator
ExecStart=/usr/bin/docker compose --project-directory /opt/timelapse-creator up --pull=missing
ExecStop=/usr/bin/docker compose --project-directory /opt/timelapse-creator stop
Restart=always
RestartSec=15
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target
UNITEOF
systemctl daemon-reload
systemctl enable timelapse-creator >/dev/null 2>&1 || true

cd "$APP_DIR"
write_compose 0
echo ">>> Compose-Konfiguration validieren ..."
docker compose config -q || die "docker compose config meldet Fehler (Compose-Datei/.env prüfen).\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> Docker-Images ziehen (${BACKEND_IMAGE} + ${FRONTEND_IMAGE}) ..."
systemctl stop timelapse-creator >/dev/null 2>&1 || true
docker compose pull || die "Docker-Image-Pull fehlgeschlagen (GHCR erreichbar? Tag ${APP_VERSION} vorhanden?).\n  Debug: cd $APP_DIR && docker compose pull"

echo ">>> CPU-Patch vorbereiten ..."
prepare_cpu_patch
PATCH_MOUNT=0
if [[ -f "$APP_DIR/patches/server.js" ]]; then
    PATCH_MOUNT=1
fi
write_compose "$PATCH_MOUNT"
docker compose config -q || die "docker compose config meldet Fehler nach CPU-Patch.\n  Debug: cd $APP_DIR && docker compose config"

echo ">>> Timelapse-Creator-Stack starten (docker compose up -d) ..."
docker compose up -d

echo ">>> systemd-Service starten (übernimmt den laufenden Stack) ..."
systemctl start timelapse-creator

echo ">>> Warte auf Web-UI (http://127.0.0.1:${UI_PORT}/) ..."
WEB_OK=""
code="000"
for _ in $(seq 1 60); do
    code=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
           "http://127.0.0.1:${UI_PORT}/" || true)
    if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
        WEB_OK=1
        break
    fi
    sleep 5
done
if [[ -z "$WEB_OK" ]]; then
    die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-keiner}).\n  Debug: cd $APP_DIR && docker compose ps -a && docker compose logs --tail 50"
fi
ok "Web-UI antwortet (HTTP ${code})"

echo ">>> Prüfe Backend-Health (http://127.0.0.1:3001/health) ..."
H_OK=""
hcode="000"
for _ in $(seq 1 30); do
    hcode=$(curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
            "http://127.0.0.1:3001/health" || true)
    if [[ "$hcode" == "200" ]]; then
        H_OK=1
        break
    fi
    sleep 2
done
if [[ -z "$H_OK" ]]; then
    die "Backend-Health antwortet nicht mit HTTP 200 (letzter Code: ${hcode:-keiner}).\n  Debug: cd $APP_DIR && docker compose logs --tail 50 backend"
fi
ok "Backend-Health antwortet (HTTP 200)"

echo ">>> Aufräumen ..."
rm -f /tmp/get-docker.sh

echo ">>> Setup abgeschlossen."
INNEREOF
}

run_inner_setup() {
    local ct_id="$1"
    header "⚙️  Installiere Timelapse Creator im Container $ct_id (${APP_VERSION})"
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    pct exec "$ct_id" -- env APP_DIR="$APP_DIR" APP_VERSION="$APP_VERSION" \
        UI_PORT="$UI_PORT" API_PORT="$API_PORT" CPU_PATCH="$CPU_PATCH" \
        HOST_DNS="${HOST_DNS:-1.1.1.1}" \
        bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/timelapse-creator-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ct_id="$1" tries=0 code=""

    header "✅ Verifikation"

    while true; do
        if pct exec "$ct_id" -- systemctl is-active --quiet timelapse-creator 2>/dev/null; then
            ok "Service timelapse-creator läuft (systemctl is-active)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Service timelapse-creator läuft nicht.\n  Debug: pct exec $ct_id -- journalctl -u timelapse-creator -e && pct exec $ct_id -- systemctl status timelapse-creator"
        fi
        sleep 1
    done

    local ps_out="" missing=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    for svc in backend frontend; do
        if ! grep -q "^${svc} " <<<"$ps_out"; then
            missing+="${svc} "
        fi
    done
    if [[ -n "$missing" ]]; then
        die "Compose-Services fehlen oder sind nicht hochgekommen: ${missing}\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR ps -a\n  Logs:  pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50"
    fi
    ok "Compose-Services laufen (backend, frontend)"

    tries=0
    code="000"
    while true; do
        code=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
               "http://127.0.0.1:${UI_PORT}/" || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Web-UI antwortet (HTTP ${code} auf Port ${UI_PORT})"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-unbekannt}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50"
        fi
        sleep 2
    done

    local hcode=""
    hcode=$(pct exec "$ct_id" -- curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
            "http://127.0.0.1:3001/health" || true)
    if [[ "$hcode" == "200" ]]; then
        ok "Backend-Health antwortet (HTTP 200 auf Port 3001)"
    else
        die "Backend-Health antwortet nicht mit HTTP 200 (Code: ${hcode:-000}).\n  Debug: pct exec $ct_id -- docker compose --project-directory $APP_DIR logs --tail 50 backend"
    fi

    local ct_ip="" host_code=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" ]]; then
        host_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                    "http://${ct_ip}:${UI_PORT}/" || true)
        if [[ "$host_code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Vom Host erreichbar: http://${ct_ip}:${UI_PORT} (HTTP ${host_code})"
        else
            warn "Im CT OK, aber vom Proxmox-Host nicht erreichbar (HTTP ${host_code:-000} über http://${ct_ip}:${UI_PORT})."
            info "Prüfe CT-Firewall (pct config $ct_id | grep -E 'net0|firewall') und Bridge-Setup."
        fi
        local host_hcode=""
        host_hcode=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
                     "http://${ct_ip}:${API_PORT}/health" || true)
        if [[ "$host_hcode" == "200" ]]; then
            ok "API-Health vom Host erreichbar: http://${ct_ip}:${API_PORT}/health (HTTP 200)"
        else
            warn "API-Health vom Host nicht erreichbar (HTTP ${host_hcode:-000} auf Port ${API_PORT})."
        fi
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "⏱️  Timelapse Creator ist bereit!"

    local ct_ip=""
    ct_ip=$(get_ct_ip "$CT_ID")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:    http://${ct_ip}:${UI_PORT}${NC}"
    echo -e "  ${GREEN}  🔌 API:       http://${ct_ip}:${API_PORT}/health${NC}"
    echo -e "  ${GREEN}  🐚 Terminal:  pct enter ${CT_ID}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔑 Root-PW:   ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer: v${INSTALLER_VERSION} (upstream ${UPSTREAM_OWNER}/${UPSTREAM_REPO})${NC}"
    echo -e "  ${GREEN}  📦 Images:    ghcr.io/${UPSTREAM_OWNER}/timelapse-creator-{backend,frontend}:${APP_VERSION}${NC}"
    if [[ "$CPU_PATCH" == "1" ]]; then
        echo -e "  ${GREEN}  🧩 CPU-Patch: aktiv (Software-Rendering, kein CUDA/NVENC nötig)${NC}"
    else
        echo -e "  ${GREEN}  🧩 CPU-Patch: AUS (Original-Image – braucht NVIDIA/CUDA für Snapshots/Rendering)${NC}"
    fi
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. http://${ct_ip}:${UI_PORT} öffnen und einen Timelapse erstellen:"
    echo "     - Foto-Upload / Video-Upload / RTSP-/HTTP-/RTMP-Stream / MQTT-Trigger"
    echo "     - Frigate Historical Scraper (Frigate-URL + Token in ${APP_DIR}/.env)"
    echo "  2. MQTT/Frigate optional in ${APP_DIR}/.env eintragen, danach:"
    echo "     ${ONE_LINER} --update  (oder im CT: cd ${APP_DIR} && docker compose up -d)"
    echo "  3. Netzlaufwerk für Foto-Import: Host-Ordner in"
    echo "     ${APP_DIR}/docker-compose.override.yml unter /mnt/photo_import/<name> mounten."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Logs:      pct exec ${CT_ID} -- docker compose --project-directory ${APP_DIR} logs -f"
    echo ""
    warn "Daten (Snapshots, Videos, SQLite-DB) liegen unter ${APP_DIR}/data im CT –"
    warn "ein --update erhält sie, pct destroy löscht sie. Backup: pct backup / vzdump."
    if [[ "$CT_IP" == "dhcp" ]]; then
        warn "CT hat DHCP – bei IP-Wechsel einfach neue IP verwenden (keine feste URL in .env)."
        warn "Empfohlen: DHCP-Reservierung im Router oder Neuinstallation mit --ip."
    fi
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "⏱️  Installiere Timelapse Creator (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            warn "Container $existing ($CT_HOSTNAME) existiert – --force: lösche und lege neu an."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing mit Hostname '$CT_HOSTNAME' existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen:  ${ONE_LINER} --force"
        fi
    fi

    [[ -n "$UI_PORT" ]]  || UI_PORT="$UI_PORT_DEFAULT"
    [[ -n "$API_PORT" ]] || API_PORT="$API_PORT_DEFAULT"
    validate_ports
    [[ -n "$CPU_PATCH" ]] || CPU_PATCH=1

    resolve_app_version "$FALLBACK_VERSION"

    # Template (Debian 13/12, arch-bewusst)
    header "🧱 Container-Template"
    local host_arch=""
    host_arch=$(dpkg --print-architecture 2>/dev/null || uname -m || true)
    case "$host_arch" in
        x86_64|amd64)   host_arch="amd64" ;;
        aarch64|arm64)  host_arch="arm64" ;;
        *) die "Nicht unterstützte Host-Architektur: '${host_arch}' (amd64/arm64 erwartet)" ;;
    esac
    info "Host-Architektur: ${host_arch}"
    local template=""
    template=$(pveam list local 2>/dev/null | awk '{print $1}' | grep -o "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" | sort -rV | head -1 || true)
    if [[ -z "$template" ]]; then
        info "Kein Debian-12/13-${host_arch}-Template vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null | grep -o "debian-1[23]-standard[^ ]*_${host_arch}\.tar\.zst" | sort -rV | head -1 || true)
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard_${host_arch}-Template gefunden (pveam available leer oder ohne diese Architektur?)."
        fi
        pveam download local "$template"
    fi
    ok "Template: $template (arch ${host_arch})"

    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="timelapse-creator-$(date +%s)"
        fi
    fi

    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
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
    pct create "$CT_ID" "local:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"

    # Startverifikation: pct create --start meldet gescheiterten Spawn NICHT
    # über den Exit-Code (sync_wait-Fehler nur auf stderr).
    local start_ok="" i
    for i in $(seq 1 15); do
        if [[ "$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')" == "running" ]]; then
            start_ok=1
            break
        fi
        sleep 1
    done
    if [[ -z "$start_ok" ]]; then
        die "Container $CT_ID startet nicht (pct create --start lief trotzdem Exit 0).\n\n  Häufigste Ursache: Template-Architektur passt nicht zum Host.\n  Prüfe: pct config $CT_ID | grep arch && dpkg --print-architecture\n  Aufräumen: pct destroy $CT_ID --purge\n  Neu (löscht den kaputten CT selbst):  ${ONE_LINER} --force"
    fi
    ok "Container $CT_ID erstellt und gestartet"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID"
    verify_installation "$CT_ID"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Timelapse Creator (Images ziehen, .env + Daten bleiben)"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    local existing_version existing_ui existing_api existing_patch
    existing_version=$(ct_env_get "$ct_id" APP_VERSION)
    existing_ui=$(ct_env_get "$ct_id" UI_PORT)
    existing_api=$(ct_env_get "$ct_id" API_PORT)
    existing_patch=$(ct_env_get "$ct_id" CPU_PATCH)

    if [[ -z "$UI_PORT" ]]; then
        UI_PORT="${existing_ui:-$UI_PORT_DEFAULT}"
    fi
    if [[ -z "$API_PORT" ]]; then
        API_PORT="${existing_api:-$API_PORT_DEFAULT}"
    fi
    validate_ports
    if [[ -z "$CPU_PATCH" ]]; then
        CPU_PATCH="${existing_patch:-1}"
    fi

    resolve_app_version "${existing_version:-$FALLBACK_VERSION}"

    run_inner_setup "$ct_id"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Daten (Snapshots/Videos/DB) + .env blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Timelapse Creator"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "ALLE Daten gehen verloren: Snapshots, Videos, SQLite-DB, .env."
    if ! $ASSUME_YES; then
        local answer=""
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
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Timelapse Creator"
    info "Installer-Version: v${INSTALLER_VERSION} | Fallback-Pin: ${FALLBACK_VERSION}"

    local ct_id
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $NF}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Stack/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    if pct exec "$ct_id" -- systemctl is-active --quiet timelapse-creator 2>/dev/null; then
        ok "Service:   timelapse-creator läuft (systemctl is-active)"
    else
        err "Service:   timelapse-creator läuft NICHT"
        info "Logs:      pct exec $ct_id -- journalctl -u timelapse-creator -e"
    fi

    local ps_out=""
    ps_out=$(pct exec "$ct_id" -- docker compose --project-directory "$APP_DIR" ps --format '{{.Service}} {{.State}}' 2>/dev/null || true)
    if [[ -n "$ps_out" ]]; then
        info "Stack:     $(echo "$ps_out" | tr '\n' ' ' | sed 's/ $//')"
    else
        warn "Stack:     docker compose ps lieferte nichts (Stack noch nie gestartet?)"
    fi

    local ver ui api patch_en patch_file
    ver=$(ct_env_get "$ct_id" APP_VERSION)
    ui=$(ct_env_get "$ct_id" UI_PORT)
    api=$(ct_env_get "$ct_id" API_PORT)
    patch_en=$(ct_env_get "$ct_id" CPU_PATCH)
    patch_file=""
    if pct exec "$ct_id" -- ls "${APP_DIR}/patches/server.js" >/dev/null 2>&1; then
        patch_file="1"
    fi
    [[ -n "$ver" ]] && info "Version:   ${ver}"
    [[ -n "$ui" ]]  && info "Web-Port:  ${ui}"
    [[ -n "$api" ]] && info "API-Port:  ${api}"
    if [[ "$patch_en" == "0" ]]; then
        warn "CPU-Patch: AUS (Original-Image; braucht NVIDIA/CUDA)"
    elif [[ "$patch_file" == "1" ]]; then
        ok "CPU-Patch: aktiv (Software libx264/Decoding)"
    else
        warn "CPU-Patch: nicht aktiv (Original-Image; ohne CUDA-GPU eingeschränkt)"
    fi

    local ct_ip="" code="" hcode=""
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -n "$ct_ip" && -n "$ui" ]]; then
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ct_ip}:${ui}/" || true)
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            ok "Web-UI:    http://${ct_ip}:${ui}  (HTTP ${code})"
        else
            warn "Web-UI:    HTTP-Code ${code:-unbekannt} von http://${ct_ip}:${ui}"
        fi
    else
        warn "Container hat keine IP (läuft er?)."
    fi
    if [[ -n "$ct_ip" && -n "$api" ]]; then
        hcode=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ct_ip}:${api}/health" || true)
        if [[ "$hcode" == "200" ]]; then
            ok "API-Health: http://${ct_ip}:${api}/health (HTTP 200)"
        else
            warn "API-Health: HTTP ${hcode:-unbekannt} von http://${ct_ip}:${api}/health"
        fi
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
