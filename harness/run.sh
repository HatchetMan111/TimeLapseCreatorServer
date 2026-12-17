#!/usr/bin/env bash
# =============================================================================
#  ⏱️  TimelapseCreator-Proxmox – Mock-Harness
#  Testet install/timelapse-creator.sh End-to-End gegen gemockte Proxmox-/
#  Docker-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pveam/curl/apt/docker/systemctl/ip/hostname/getent als Mocks (Fakebin)
#   - Inner-Script läuft ECHT (Pfade auf Mock-Root umgeschrieben, Docker &
#     systemctl gemockt) – inkl. Bootstrap auf nacktem Debian (kein curl/docker)
#   - CPU-Patch wird mit einer Fixture-server.js wirklich angewendet (sed) und
#     auf CUDA/NVENC-Freiheit geprüft
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
SCRIPT="/home/phil/Proxmox-Scripts/TimelapseCreator-Proxmox/install/timelapse-creator.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }

MK=$(mktemp -d /tmp/timelapse-creator-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
trap 'if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi' EXIT
HS="$MK/state"
HOSTBIN="$MK/bin-host"
INNERBIN="$MK/bin-inner"
CASES="$MK/cases"; mkdir -p "$HS" "$HOSTBIN" "$INNERBIN" "$CASES" \
    "$MK/etc" "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
CT_IP="10.120.5.42"
VER="v1.1.0"

echo "$CT_IP" > "$HS/ct_ip"
: > "$HS/ct_list"
echo "getent_mode=ok" > "$HS/getent_mode"

# Fixture für server.js (enthält die exakt gleichen CUDA/NVENC-Muster wie
# upstream v1.1.0/backend/server.js – der CPU-Patch muss sie alle entfernen).
cat > "$MK/fixture-server.js" <<'FIXEOF'
'use strict';
const ffmpeg = require('fluent-ffmpeg');
const isScraper = false;
const codec = { type: 'software', inputOptions: [] };
const fps = 10;
const rtmpUrl = 'rtmp://example/live';
const snapshotFile = '/tmp/snap.jpg';
const display = ':0.0';
const sessionDir = '/tmp/s';
const inputOptions = isScraper
  ? [...codec.inputOptions, '-f concat', '-safe', '0', '-r', fps.toString()]
  : ['-hwaccel cuda', '-f concat', '-safe', '0', '-r', fps.toString()];
let ffmpegCmd = `ffmpeg -hwaccel cuda -timeout 10000000 -i "${rtmpUrl}" -vframes 1 -q:v 2 -y "${snapshotFile}"`;
let inputOptions2 = `-hwaccel cuda -f v4l2`;
const args = [
  '-hwaccel', 'cuda',     // Enable Nvidia hardware acceleration for decoding
  '-frames:v', '1'
];
const testOptions = ['-hwaccel', 'cuda', '-timeout 10000000'];
ffmpeg().inputOptions(['-hwaccel', 'cuda']);
const mp4OutputOptions = [
  '-c:v', 'h264_nvenc',
  '-pix_fmt', 'yuv420p',
  '-preset', 'fast',
  '-cq', '23'
];
module.exports = { inputOptions, ffmpegCmd, inputOptions2, args, testOptions, mp4OutputOptions };
FIXEOF

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""

pass() { PASSED=$((PASSED+1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED+1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

t()    { CUR_NAME="$1"; CUR_DIR=$(mktemp -d "$CASES/case.XXXXXX"); }
assert_exit() {
    local want="$1" got="$2"
    if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
    else fail "exit=$got, erwartet $want"; fi
}
assert_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
    else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
    if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
    else pass "Ausgabe enthält nicht (korrekt): $1"; fi
}
assert_file() {
    if [[ -f "$1" ]]; then pass "Datei: $1"
    else fail "Datei fehlt: $1"; fi
}
assert_no_file() {
    if [[ -f "$1" ]]; then fail "Datei existiert (sollte nicht): $1"
    else pass "Datei fehlt (korrekt): $1"; fi
}
assert_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
    else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_fregex() {
    if [[ -f "$1" ]] && /bin/grep -qE -- "$2" "$1"; then pass "$(basename "$1") matcht: $2"
    else fail "$(basename "$1") matcht NICHT: $2"; fi
}
assert_no_fcontains() {
    if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
    else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
    else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
    local needle="$1" got
    got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "Kein Call: $needle"
    else fail "Unerwarteter Call ($got): $needle"; fi
}
assert_docker() {
    local want="$1" needle="$2" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -ge "$want" ]]; then pass "Docker-Calls ≥$want: $needle (ist $got)"
    else fail "Docker-Calls <$want: $needle (ist $got)"; fi
}
assert_no_docker() {
    local needle="$1" got
    got=$(/bin/grep -cF -- "$needle" "$HS/docker_calls.log" 2>/dev/null || true)
    if [[ "$got" -eq 0 ]]; then pass "Kein Docker-Call: $needle"
    else fail "Unerwarteter Docker-Call ($got): $needle"; fi
}

# ── Mock-Umgebung bauen (env -i: Profil-Funktionen wie grep→ugrep meiden) ──
realbin() { env -i /bin/bash -c "type -P $1" || { echo "✘ real binary fehlt: $1"; exit 1; }; }
link_real() {
    local dest="$1"; shift
    local b
    for b in "$@"; do ln -sf "$(realbin "$b")" "$dest/$b"; done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
    seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date ls touch \
    stat id uname hostname
ln -sf "$MK/mock-curl"  "$HOSTBIN/curl"
ln -sf "$MK/mock-pct"   "$HOSTBIN/pct"
ln -sf "$MK/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$MK/mock-sleep" "$HOSTBIN/sleep"
ln -sf "$MK/mock-sleep" "$INNERBIN/sleep"

# Inner-Fakebin: nacktes Debian simulieren (KEIN curl, KEIN docker)
link_real "$INNERBIN" bash sh env awk sed grep cut head tail tr od seq cat mv cp rm \
    mkdir chmod dirname basename sort uniq ls touch readlink stat uname \
    tee openssl wc ln base64 id
ln -sf "$MK/mock-aptget"    "$INNERBIN/apt-get"
ln -sf "$MK/mock-systemctl" "$INNERBIN/systemctl"
ln -sf "$MK/mock-ip"        "$INNERBIN/ip"
ln -sf "$MK/mock-hostname"  "$INNERBIN/hostname"
ln -sf "$MK/mock-getent"    "$INNERBIN/getent"

seed_inner_tools() {
    ln -sf "$MK/mock-curl"   "$INNERBIN/curl"
    ln -sf "$MK/mock-docker" "$INNERBIN/docker"
}
unseed_inner_tools() {
    rm -f "$INNERBIN/curl" "$INNERBIN/docker"
}

# ══════════════════════════ Mock-Binaries ══════════════════════════════════
cat > "$MK/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MK/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?HARNESS_STATE fehlt}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi

case "$cmd" in
    list)
        printf 'VMID       Status     Lock Name\n'
        [[ -s "$HS/ct_list" ]] && cat "$HS/ct_list"
        exit 0 ;;
    status)
        f="$HS/ct_${id}.status"
        [[ -f "$f" ]] || exit 2
        echo "status: $(cat "$f")"; exit 0 ;;
    create)
        echo "pct $*" >> "$HS/calls.log"
        if [[ -f "$HS/create_fail" ]]; then echo "mock: create fehlgeschlagen" >&2; exit 255; fi
        tmpl="$1"; shift
        tmpl_base="${tmpl##*/}"
        if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
            echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
        fi
        { echo "TEMPLATE=$tmpl"; echo "ARGS=$*"; } > "$HS/ct_${id}.create"
        hostname="ct-$id"
        prev=""
        for a in "$@"; do
            if [[ "$prev" == "--hostname" ]]; then hostname="$a"; fi
            prev="$a"
        done
        echo "$id running $hostname" >> "$HS/ct_list"
        echo "running" > "$HS/ct_${id}.status"
        echo "$hostname" > "$HS/ct_${id}.hostname"
        if [[ -f "$HS/spawn_fail" ]]; then
            echo "sync_wait: 34 An error occurred in another process (expected sequence number 7)" >&2
            echo "__lxc_start: 2127 Failed to spawn container \"$id\"" >&2
            /bin/sed -i "s|^$id .*|$id stopped $hostname|" "$HS/ct_list"
            echo "stopped" > "$HS/ct_${id}.status"
            exit 0
        fi
        exit 0 ;;
    start)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "running" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    stop)
        [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
        echo "stopped" > "$HS/ct_${id}.status"
        /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
        exit 0 ;;
    destroy)
        /bin/sed -i "/^$id /d" "$HS/ct_list"
        rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}.hostname"
        exit 0 ;;
    push)
        src="$1"; dst="$2"; shift 2
        mkdir -p "$MK$(dirname "$dst")"
        # Inner-Script: /tmp/ und /etc/ auf Mock-Root umschreiben (Reihenfolge wichtig).
        /bin/sed -e "s|/tmp/|$MK/tmp/|g" -e "s|/etc/|$MK/etc/|g" "$src" > "$MK$dst"
        exit 0 ;;
    exec)
        [[ "${1:-}" == "--" ]] && shift
        envs=()
        if [[ "${1:-}" == "env" ]]; then
            shift
            while [[ "${1:-}" == *=* && "${1:-}" != -* ]]; do envs+=("$1"); shift; done
        fi
        if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
            echo "mock: CT $id läuft nicht" >&2
            echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
            exit 255
        fi
        if [[ -f "$HS/exec_fail" ]]; then
            echo "mock: exec erzwingt Fehler" >&2
            exit 255
        fi
        INNERBIN="$MK/bin-inner"
        rewrite_path() {
            local a="$1"
            a="${a//\/opt\/timelapse-creator/$MK/opt/timelapse-creator}"
            a="${a//\/root\//$MK/root/}"
            a="${a//\/var\/log/$MK/var/log}"
            a="${a//\/etc\//$MK/etc/}"
            printf '%s' "$a"
        }
        newargs=()
        for a in "$@"; do
            newargs+=("$(rewrite_path "$a")")
        done
        newenvs=()
        for a in ${envs[@]+"${envs[@]}"}; do
            newenvs+=("$(rewrite_path "$a")")
        done
        exec env -i PATH="$INNERBIN" \
            HARNESS_STATE="$HS" MKROOT="$MK" \
            HOME=/root TERM=dumb LANG=C.UTF-8 \
            ${newenvs[@]+"${newenvs[@]}"} \
            "${newargs[@]}"
        ;;
    enter|config|rollback|clone|resume|suspend|reboot|snapshot|delvolume|mount|resize|move|reindex|set)
        exit 0 ;;
    *)
        echo "mock-pct: unbekannter Befehl $cmd" >&2; exit 1 ;;
esac
EOF

cat > "$MK/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
TMPL="local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"
TMPL_ARM="local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst"
case "${1:-}" in
    list)
        if [[ -f "$HS/template_downloaded" && ! -f "$HS/pveam_empty" ]]; then
            echo "$TMPL  123456789"
            [[ -f "$HS/pveam_both_arch" ]] && echo "$TMPL_ARM  123456789"
        fi
        exit 0 ;;
    available)
        if [[ ! -f "$HS/pveam_empty" ]]; then
            echo "system          $TMPL  123456789"
            [[ -f "$HS/pveam_both_arch" ]] && echo "system          $TMPL_ARM  123456789"
        fi
        exit 0 ;;
    update)   exit 0 ;;
    download)
        mkdir -p "$HS/templates"
        touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
        touch "$HS/templates/debian-13-standard_13.6-1_arm64.tar.zst"
        touch "$HS/template_downloaded"
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
orig_args="$*"
outfile=""; writeout=""; url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) outfile="${2:-}"; shift 2 ;;
        -w) writeout="${2:-}"; shift 2 ;;
        --retry|--max-time) shift 2 ;;
        -*) shift ;;
        *) case "$1" in http://*|https://*) url="$1" ;; esac; shift ;;
    esac
done
echo "curl $orig_args" >> "$HS/calls.log" 2>/dev/null || true

case "$url" in
    https://get.docker.com)
        [[ -n "$outfile" ]] || { echo "curl mock: get.docker.com ohne -o" >&2; exit 1; }
        cat > "$outfile" <<'STUB'
#!/usr/bin/env bash
# get.docker.com-Mock-Stub: "installiert" docker-CLI + compose-plugin
INNERBIN_DIR="${MKROOT:?MKROOT fehlt}/bin-inner"
ln -sf "$MKROOT/mock-docker" "$INNERBIN_DIR/docker" 2>/dev/null
exit 0
STUB
        chmod +x "$outfile"
        exit 0 ;;
    *api.github.com/repos/ryang3d/Timelapse-Creator/releases/latest)
        [[ -f "$HS/api_fail" ]] && exit 22
        tag=$(cat "$HS/latest_tag" 2>/dev/null || echo "v1.1.0")
        printf '{\n  "tag_name": "%s"\n}\n' "$tag"
        exit 0 ;;
    *raw.githubusercontent.com/ryang3d/Timelapse-Creator/*/backend/server.js)
        [[ -f "$HS/raw_fail" ]] && exit 22
        if [[ -n "$outfile" ]]; then
            cp "$MK/fixture-server.js" "$outfile"
        fi
        exit 0 ;;
esac

code="200"
if [[ -z "${MKROOT:-}" ]]; then
    [[ -f "$HS/host_curl_fail" ]] && code="000"
else
    if [[ "$url" == */health ]]; then
        [[ -f "$HS/fail_api" ]] && code="000"
    else
        [[ -f "$HS/fail_web" ]] && code="000"
        [[ -f "$HS/web_302" ]] && code="302"
    fi
fi
if [[ -n "$writeout" ]]; then
    printf '%s' "$code"
else
    echo "$code"
fi
[[ "$code" == "000" ]] && exit 7 || exit 0
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/docker_calls.log"
sub="${1:-}"
case "$sub" in
    --version|-v) echo "Docker version 27.5.1, build mock"; exit 0 ;;
    info) exit 0 ;;
    run)
        [[ -f "$HS/patch_check_fail" ]] && exit 1
        exit 0 ;;
    compose)
        shift
        while [[ "${1:-}" == --* ]]; do
            case "$1" in
                --project-directory|--file|-f) shift 2 ;;
                *) shift ;;
            esac
        done
        c="${1:-}"
        case "$c" in
            version) echo "Docker Compose version v2.39.2"; exit 0 ;;
            config)
                [[ -f "$HS/docker_config_fail" ]] && exit 1
                exit 0 ;;
            pull)
                [[ -f "$HS/pull_fail" ]] && exit 1
                exit 0 ;;
            up)     touch "$HS/stack_up"; exit 0 ;;
            stop)   rm -f "$HS/stack_up"; exit 0 ;;
            ps)
                [[ -f "$HS/ps_empty" ]] && exit 0
                if [[ -f "$HS/stack_up" ]]; then
                    if [[ -f "$HS/backend_down" ]]; then
                        printf 'frontend running\n'
                    elif [[ -f "$HS/frontend_down" ]]; then
                        printf 'backend running\n'
                    else
                        printf 'backend running\nfrontend running\n'
                    fi
                fi
                exit 0 ;;
            logs)   echo "mock-compose-log-line"; exit 0 ;;
            *)      exit 0 ;;
        esac ;;
    *) echo "mock-docker: $sub (ignored)"; exit 0 ;;
esac
EOF

cat > "$MK/mock-systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "systemctl $*" >> "$HS/calls.log"
unitdir="$MK/etc/systemd/system"
sub="${1:-}"
case "$sub" in
    daemon-reload) exit 0 ;;
    enable)
        mkdir -p "$unitdir"; echo "${2:-}" >> "$HS/enabled_units"; exit 0 ;;
    start)
        if [[ "${2:-}" == "timelapse-creator" ]]; then
            [[ -f "$unitdir/timelapse-creator.service" ]] || { echo "mock: timelapse-creator.service fehlt" >&2; exit 1; }
            touch "$HS/tc_active"
        elif [[ "${2:-}" == "docker" ]]; then
            touch "$HS/docker_active"
        fi
        exit 0 ;;
    stop)
        case "${2:-}" in
            timelapse-creator) rm -f "$HS/tc_active" ;;
            docker) rm -f "$HS/docker_active" ;;
        esac
        exit 0 ;;
    is-active)
        svc="${3:-${2:-}}"
        if [[ "$svc" == "timelapse-creator" && -f "$HS/tc_active" ]]; then exit 0; fi
        if [[ "$svc" == "docker" && -f "$HS/docker_active" ]]; then exit 0; fi
        exit 3 ;;
    status) echo "mock: ${2:-} active-ish"; exit 0 ;;
    *) exit 0 ;;
esac
EOF

cat > "$MK/mock-ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
printf '2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP group default qlen 1000\n'
printf '    inet %s/24 scope global eth0\n       valid_lft forever preferred_lft forever\n' "$IP"
exit 0
EOF

cat > "$MK/mock-hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ -f "$HS/no_hostname_ip" ]]; then exit 0; fi
IP=$(cat "$HS/ct_ip" 2>/dev/null || echo "10.120.5.42")
if [[ "${1:-}" == "-I" ]]; then printf '%s 2601:db8::1 \n' "$IP"; exit 0; fi
echo "timelapse-creator"; exit 0
EOF

cat > "$MK/mock-getent" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
mode="ok"
[[ -f "$HS/getent_mode" ]] && mode=$(/bin/sed -n 's/^getent_mode=//p' "$HS/getent_mode")
case "$mode" in
    ok) exit 0 ;;
    fail) exit 2 ;;
    fail_then_ok)
        n=$(cat "$HS/getent_count" 2>/dev/null || echo 0)
        n=$((n+1)); echo "$n" > "$HS/getent_count"
        [[ "$n" -le 9 ]] && exit 2
        exit 0 ;;
esac
exit 0
EOF

cat > "$MK/mock-aptget" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
INNERBIN_DIR="$MK/bin-inner"
echo "apt-get $*" >> "$HS/calls.log"
if [[ " $* " == *" install "* ]]; then
    for a in "$@"; do
        if [[ "$a" == "curl" && ! -e "$INNERBIN_DIR/curl" ]]; then
            ln -sf "$MK/mock-curl" "$INNERBIN_DIR/curl"
        fi
        if [[ "$a" == docker* && ! -e "$INNERBIN_DIR/docker" ]]; then
            ln -sf "$MK/mock-docker" "$INNERBIN_DIR/docker"
        fi
    done
fi
exit 0
EOF

chmod +x "$MK"/mock-* "$MK"/bin-host/* "$MK"/bin-inner/* 2>/dev/null

# ── Runner ─────────────────────────────────────────────────────────────────
reset_state() {
    rm -rf "$HS" "$MK/opt/timelapse-creator" "$MK/etc/systemd/system"; mkdir -p "$HS" "$HS/templates" \
        "$MK/etc/systemd/system" "$MK/etc/dhcp" \
        "$MK/opt" "$MK/root" "$MK/var/log" "$MK/tmp"
    echo "$CT_IP" > "$HS/ct_ip"
    : > "$HS/ct_list"
    echo "getent_mode=ok" > "$HS/getent_mode"
    unseed_inner_tools
}
run_installer() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_stdin() {
    local input="$1"; shift
    ( printf '%s\n' "$input" | unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_devnull() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
run_installer_bash_c() {
    ( unshare -rm env -i PATH="$HOSTBIN:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
        bash -c "$(cat "$SCRIPT")" "--status" > "$CUR_DIR/out.log" 2>&1 )
    echo $?
}
seed_ct() {
    reset_state
    echo "200 running timelapse-creator" > "$HS/ct_list"
    echo "running" > "$HS/ct_200.status"
    echo "timelapse-creator" > "$HS/ct_200.hostname"
    mkdir -p "$MK/opt/timelapse-creator/patches" "$MK/etc/systemd/system" "$MK/etc" "$MK/var/log"
    seed_inner_tools
    touch "$HS/stack_up" "$HS/tc_active" "$HS/template_downloaded"
    touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
    touch "$MK/etc/systemd/system/timelapse-creator.service"
    cat > "$MK/opt/timelapse-creator/docker-compose.yaml" <<COMPOSESEED
name: timelapse-creator

services:
  backend:
    image: ghcr.io/ryang3d/timelapse-creator-backend:${VER}
  frontend:
    image: ghcr.io/ryang3d/timelapse-creator-frontend:${VER}
COMPOSESEED
    cat > "$MK/opt/timelapse-creator/.env" <<ENVSEED
APP_VERSION=${VER}
UI_PORT=3011
API_PORT=3001
CPU_PATCH=1
MQTT_BROKER_URL=
MQTT_PORT=
MQTT_USERNAME=
MQTT_PASSWORD=
FRIGATE_API_URL=
FRIGATE_RTSP_HOST=
FRIGATE_API_TOKEN=
IMPORT_PARENT_PATH=/mnt/photo_import
VIDEO_UPLOAD_LIMIT_MB=500
ENVSEED
    cp "$MK/fixture-server.js" "$MK/opt/timelapse-creator/patches/server.js"
    cp "$MK/fixture-server.js" "$MK/opt/timelapse-creator/patches/server.js.orig"
    chmod 600 "$MK/opt/timelapse-creator/.env"
}

ENV_PATH="$MK/opt/timelapse-creator/.env"
COMPOSE_PATH="$MK/opt/timelapse-creator/docker-compose.yaml"
UNIT_PATH="$MK/etc/systemd/system/timelapse-creator.service"
PATCH_PATH="$MK/opt/timelapse-creator/patches/server.js"
PATCH_ORIG="$MK/opt/timelapse-creator/patches/server.js.orig"

echo "════════════════════════════════════════════════════════════"
echo " ⏱️  TimelapseCreator-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Grundlagen ════════════════
t "--help"
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "Timelapse Creator – Proxmox-Installer"
assert_out "--update"
assert_out "--no-cpu-patch"

t "unbekannte Option"
ec=$(run_installer --schnulli); assert_exit 1 "$ec"
assert_out "Unbekannte Option: --schnulli"

t "--port ungültig"
ec=$(run_installer --port abc); assert_exit 1 "$ec"
assert_out "Ungültiger Port: 'abc'"

t "--api-port ungültig"
ec=$(run_installer --api-port abc); assert_exit 1 "$ec"
assert_out "Ungültiger API-Port: 'abc'"

t "--port == --api-port (zwei Ports Pflicht)"
ec=$(run_installer --port 3011 --api-port 3011); assert_exit 1 "$ec"
assert_out "dürfen nicht identisch sein"

t "--version ungültig (Sonderzeichen)"
ec=$(run_installer --version "v1 rm -rf"); assert_exit 1 "$ec"
assert_out "Ungültige Versions-Pin-Angabe"

t "\$0-Fallback (bash -c-Muster: Option als \$0)"
ec=$(run_installer_bash_c); assert_exit 0 "$ec"
assert_out "Status Timelapse Creator"

t "nächste freie CT-ID (200-202 belegt)"
reset_state
printf '200 running foo\n201 running bar\n202 running baz\n' > "$HS/ct_list"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Nächste freie CT-ID: 203"
assert_fcontains "$HS/ct_203.create" "hostname timelapse-creator"

t "pct list ohne Lock-Spalte (Name \$NF)"
reset_state
printf '200 running timelapse-creator' > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
seed_inner_tools
touch "$HS/stack_up" "$HS/tc_active" "$HS/template_downloaded"
mkdir -p "$MK/opt/timelapse-creator" "$MK/etc/systemd/system"
touch "$MK/etc/systemd/system/timelapse-creator.service"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – timelapse-creator"

# ════════════════ B. Install End-to-End ════════════════
t "Install End-to-End (nacktes Debian: curl+docker bootstrappen)"
reset_state
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Container-IP: $CT_IP"
assert_out "DNS im Container funktioniert (3x bestätigt)"
assert_out "Aktuelle Upstream-Version: ${VER}"
assert_out "debian-13-standard_13.2"
assert_fcontains "$HS/ct_200.create" "unprivileged"
assert_fcontains "$HS/ct_200.create" "nesting=1,keyctl=1"
assert_fcontains "$HS/ct_200.create" "onboot 1"
assert_fcontains "$HS/ct_200.create" "memory 4096"
assert_fcontains "$HS/ct_200.create" "swap 1024"
assert_fregex "$HS/ct_200.create" "rootfs local-lvm:16"
assert_fcontains "$HS/ct_200.create" "firewall=0"
assert_calls 1 "install -y -qq curl"
assert_calls 1 "https://get.docker.com"
assert_docker 1 "pull"
assert_docker 1 "up"
assert_out "CPU-Patch aktiv (CUDA/NVENC → Software libx264, Decoding ohne hwaccel)"
assert_out "⏱️  Timelapse Creator ist bereit!"
assert_out "http://$CT_IP:3011"
assert_out "http://$CT_IP:3001/health"
assert_out "Service timelapse-creator läuft (systemctl is-active)"
assert_out "Compose-Services laufen (backend, frontend)"
assert_out "Web-UI antwortet (HTTP 200 auf Port 3011)"
assert_out "Backend-Health antwortet (HTTP 200 auf Port 3001)"
assert_out "API-Health vom Host erreichbar: http://$CT_IP:3001/health (HTTP 200)"
assert_out "Vom Host erreichbar: http://$CT_IP:3011 (HTTP 200)"
assert_out "Status:    bash -c"
assert_out "Update:    bash -c"
assert_out "Deinstall: bash -c"

t "Compose-Datei: Pin, Ports, Härtung, CPU-Patch-Mount"
assert_file "$COMPOSE_PATH"
assert_fcontains "$COMPOSE_PATH" "name: timelapse-creator"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/ryang3d/timelapse-creator-backend:${VER}"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/ryang3d/timelapse-creator-frontend:${VER}"
assert_fcontains "$COMPOSE_PATH" '      - "3011:80"'
assert_fcontains "$COMPOSE_PATH" '      - "3001:3001"'
assert_no_fcontains "$COMPOSE_PATH" "3002:3002"
assert_fcontains "$COMPOSE_PATH" "restart: unless-stopped"
assert_fcontains "$COMPOSE_PATH" "condition: service_healthy"
assert_fcontains "$COMPOSE_PATH" "./patches/server.js:/app/server.js:ro"
assert_fcontains "$COMPOSE_PATH" "./data/snapshots:/app/snapshots"
assert_fcontains "$COMPOSE_PATH" "./data/videos:/app/videos"
assert_fcontains "$COMPOSE_PATH" "./data/db:/app/data"
assert_fcontains "$COMPOSE_PATH" "./data/photo-import:/mnt/photo_import"
assert_fcontains "$COMPOSE_PATH" "MQTT_BROKER_URL: \${MQTT_BROKER_URL:-}"
assert_fcontains "$COMPOSE_PATH" "FRIGATE_API_TOKEN: \${FRIGATE_API_TOKEN:-}"
assert_fcontains "$COMPOSE_PATH" "VIDEO_UPLOAD_LIMIT_MB: \${VIDEO_UPLOAD_LIMIT_MB:-500}"
assert_fcontains "$COMPOSE_PATH" "http://127.0.0.1:3001/health"

t ".env vollständig, Defaults & chmod 600"
assert_file "$ENV_PATH"
assert_fregex "$ENV_PATH" '^APP_VERSION=v1\.1\.0$'
assert_fregex "$ENV_PATH" '^UI_PORT=3011$'
assert_fregex "$ENV_PATH" '^API_PORT=3001$'
assert_fregex "$ENV_PATH" '^CPU_PATCH=1$'
assert_fregex "$ENV_PATH" '^IMPORT_PARENT_PATH=/mnt/photo_import$'
assert_fregex "$ENV_PATH" '^VIDEO_UPLOAD_LIMIT_MB=500$'
assert_fregex "$ENV_PATH" '^MQTT_BROKER_URL=$'
assert_fregex "$ENV_PATH" '^FRIGATE_API_URL=$'
env_mode=$(/bin/stat -c '%a' "$ENV_PATH" 2>/dev/null || echo "?")
if [[ "$env_mode" == "600" ]]; then pass ".env chmod 600"
else fail ".env chmod 600 (ist $env_mode)"; fi

t "CPU-Patch: server.js gepatcht (kein CUDA/NVENC mehr), Original erhalten"
assert_file "$PATCH_PATH"
assert_file "$PATCH_ORIG"
if /bin/grep -qE "hwaccel.*cuda|h264_nvenc" "$PATCH_PATH"; then
    fail "CUDA/NVENC noch im gepatchten server.js"
else
    pass "kein hwaccel/cuda/nvenc mehr im Patch"
fi
assert_fcontains "$PATCH_PATH" "'libx264'"
assert_fcontains "$PATCH_PATH" "'-crf', '23'"
assert_no_fcontains "$PATCH_PATH" "-hwaccel cuda"
assert_fcontains "$PATCH_ORIG" "-hwaccel cuda"

t "systemd-Unit: Restart=always + Compose-Attach"
assert_file "$UNIT_PATH"
assert_fcontains "$UNIT_PATH" "Restart=always"
assert_fcontains "$UNIT_PATH" "RestartSec=15"
assert_fcontains "$UNIT_PATH" "ExecStart=/usr/bin/docker compose --project-directory /opt/timelapse-creator up --pull=missing"
assert_fcontains "$UNIT_PATH" "After=network-online.target docker.service"
assert_fcontains "$UNIT_PATH" "Requires=docker.service"
assert_fcontains "$UNIT_PATH" "WantedBy=multi-user.target"

t "Install mit --port 4545 --api-port 4555"
reset_state
ec=$(run_installer --port 4545 --api-port 4555); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" '"4545:80"'
assert_fcontains "$COMPOSE_PATH" '"4555:3001"'
assert_fregex "$ENV_PATH" '^UI_PORT=4545$'
assert_fregex "$ENV_PATH" '^API_PORT=4555$'
assert_out "http://$CT_IP:4545"
assert_out "http://$CT_IP:4555/health"

t "Install mit --version v1.0.0 (Image-Pin)"
reset_state
ec=$(run_installer --version v1.0.0); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/ryang3d/timelapse-creator-backend:v1.0.0"
assert_fcontains "$COMPOSE_PATH" "image: ghcr.io/ryang3d/timelapse-creator-frontend:v1.0.0"
assert_calls 1 "raw.githubusercontent.com/ryang3d/Timelapse-Creator/v1.0.0/backend/server.js"
assert_fregex "$ENV_PATH" '^APP_VERSION=v1\.0\.0$'

t "Install: neuestes Release wird von GitHub aufgelöst (latest_tag v1.2.3)"
reset_state
echo "v1.2.3" > "$HS/latest_tag"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Aktuelle Upstream-Version: v1.2.3"
assert_fcontains "$COMPOSE_PATH" "timelapse-creator-backend:v1.2.3"
assert_calls 1 "api.github.com/repos/ryang3d/Timelapse-Creator/releases/latest"

t "Install: Release-API down → Fallback-Pin v1.1.0 + Warnung"
reset_state
touch "$HS/api_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Release-API nicht erreichbar – nutze Fallback-Pin v1.1.0"
assert_fcontains "$COMPOSE_PATH" "timelapse-creator-backend:v1.1.0"

t "Install mit statischer IP (--ip)"
reset_state
echo "192.168.178.77" > "$HS/ct_ip"
ec=$(run_installer --ip 192.168.178.77/24 --gateway 192.168.178.1); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_200.create" "ip=192.168.178.77/24,gateway=192.168.178.1"
assert_out "http://192.168.178.77:3011"

t "Install: Web-UI antwortet mit 302 – auch ok"
reset_state
touch "$HS/web_302"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Web-UI antwortet (HTTP 302 auf Port 3011)"

t "Install --no-cpu-patch: Original-Image, kein Mount, kein Patch-Download"
reset_state
ec=$(run_installer --no-cpu-patch); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" '^CPU_PATCH=0$'
assert_no_fcontains "$COMPOSE_PATH" "./patches/server.js:/app/server.js:ro"
assert_no_file "$PATCH_PATH"
assert_out "CPU-Patch deaktiviert (--no-cpu-patch)"
assert_out "CPU-Patch: AUS (Original-Image – braucht NVIDIA/CUDA"
assert_no_calls "backend/server.js"

t "Install: raw server.js nicht ladbar → Warnung, Original-Image aktiv"
reset_state
touch "$HS/raw_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "server.js für CPU-Patch nicht ladbar"
assert_no_fcontains "$COMPOSE_PATH" "./patches/server.js:/app/server.js:ro"
assert_no_file "$PATCH_PATH"

t "Install: Patch-Syntaxcheck fail → Warnung, Original-Image aktiv"
reset_state
touch "$HS/patch_check_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "CPU-Patch-Prüfung fehlgeschlagen"
assert_no_fcontains "$COMPOSE_PATH" "./patches/server.js:/app/server.js:ro"
assert_no_file "$PATCH_PATH"

t "Install: Compose-Service backend fehlt → die() mit Debug-Kette"
reset_state
touch "$HS/backend_down"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Compose-Services fehlen oder sind nicht hochgekommen: backend"
assert_out "--project-directory /opt/timelapse-creator ps -a"

t "Install: Web-UI tot (Inner-Die) → komplette Fehlerkette"
reset_state
touch "$HS/fail_web"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Web-UI antwortet nicht"
assert_out "docker compose logs --tail 50"

t "Install: Backend-Health tot (Inner-Die) → komplette Fehlerkette"
reset_state
touch "$HS/fail_api"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Backend-Health antwortet nicht mit HTTP 200"
assert_out "docker compose logs --tail 50 backend"

t "Install: Docker-Pull schlägt fehl → die() mit Debug-Hinweis"
reset_state
touch "$HS/pull_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Docker-Image-Pull fehlgeschlagen"
assert_out "docker compose pull"

t "Install: CT existiert bereits → die() mit Update-Hinweis"
reset_state
echo "200 running timelapse-creator" > "$HS/ct_list"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "existiert bereits"
assert_out "--update"

t "Install --force: bestehender CT wird gelöscht und neu angelegt"
reset_state
echo "200 running timelapse-creator" > "$HS/ct_list"
echo "running" > "$HS/ct_200.status"
echo "timelapse-creator" > "$HS/ct_200.hostname"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
ec=$(run_installer --force); assert_exit 0 "$ec"
assert_calls 1 "pct destroy 200 --purge"
assert_out "neu an"
assert_fcontains "$HS/ct_200.create" "hostname timelapse-creator"

t "Install: pct create schlägt fehl → komplette Fehlerkette + --debug-Hinweis"
reset_state
touch "$HS/create_fail"
ec=$(run_installer); assert_exit 255 "$ec"
assert_out "Installationsfehler – Exit-Code 255"
assert_out "Fehlgeschlagener Befehl"
assert_out "Neu ausführen mit vollem bash -x-Trace"

t "Install: arm64-Template im Cache (Decoy) → Arch-Filter wählt amd64"
reset_state
touch "$HS/pveam_both_arch"
seed_inner_tools
touch "$HS/template_downloaded"
touch "$HS/templates/debian-13-standard_13.2-1_amd64.tar.zst"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "Host-Architektur: amd64"
assert_out "Template: debian-13-standard_13.2-1_amd64.tar.zst (arch amd64)"
assert_fcontains "$HS/ct_200.create" "local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst"
if /bin/grep -q "arm64" "$HS/ct_200.create"; then fail "arm64-Rootfs angelegt (sollte amd64 sein)"
else pass "create nur mit amd64-Template"; fi

t "Install: pct create Exit 0 trotz Spawn-Fail → die() mit --force-Hinweis"
reset_state
touch "$HS/spawn_fail"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "Container 200 startet nicht (pct create --start lief trotzdem Exit 0)"
assert_out "Template-Architektur passt nicht zum Host"
assert_out "--force"

t "Install: DNS tot ohne Fallback-Erfolg → die() mit Diagnose"
reset_state
echo "getent_mode=fail" > "$HS/getent_mode"
ec=$(run_installer); assert_exit 1 "$ec"
assert_out "DNS im Container weiterhin ohne Funktion"
assert_out "Port 53"

t "Install: Host-Erreichbarkeit kaputt → Warnung, Installation grün"
reset_state
touch "$HS/host_curl_fail"
ec=$(run_installer); assert_exit 0 "$ec"
assert_out "vom Proxmox-Host nicht erreichbar"

# ════════════════ C. Update ════════════════
t "--update: Nutzer-.env bleibt (MQTT, Limit), Images neu gezogen"
seed_ct
/bin/sed -i 's/^MQTT_BROKER_URL=.*/MQTT_BROKER_URL=mqtt:\/\/broker.local:1883/' "$ENV_PATH"
/bin/sed -i 's/^VIDEO_UPLOAD_LIMIT_MB=.*/VIDEO_UPLOAD_LIMIT_MB=900/' "$ENV_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_docker 1 "pull"
assert_fcontains "$ENV_PATH" "MQTT_BROKER_URL=mqtt://broker.local:1883"
assert_fcontains "$ENV_PATH" "VIDEO_UPLOAD_LIMIT_MB=900"
assert_fregex "$ENV_PATH" '^APP_VERSION=v1\.1\.0$'
assert_out "Update abgeschlossen – Daten (Snapshots/Videos/DB) + .env blieben erhalten."
assert_file "$PATCH_PATH"

t "--update --version v1.2.0 → Compose + .env mit neuem Pin, Patch vom neuen Tag"
seed_ct
ec=$(run_installer --update --version v1.2.0); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" "timelapse-creator-backend:v1.2.0"
assert_fcontains "$COMPOSE_PATH" "timelapse-creator-frontend:v1.2.0"
assert_fregex "$ENV_PATH" '^APP_VERSION=v1\.2\.0$'
assert_calls 1 "raw.githubusercontent.com/ryang3d/Timelapse-Creator/v1.2.0/backend/server.js"

t "--update: Release-API down → bestehende .env-Version bleibt"
seed_ct
/bin/sed -i 's/^APP_VERSION=.*/APP_VERSION=v1.0.0/' "$ENV_PATH"
touch "$HS/api_fail"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_out "Release-API nicht erreichbar – nutze Fallback-Pin v1.0.0"
assert_fcontains "$COMPOSE_PATH" "timelapse-creator-backend:v1.0.0"

t "--update auf gestopptem CT → startet ihn selbst"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_calls 1 "pct start 200"
assert_out "läuft nicht (Status: stopped) – starte ihn"

t "--update: vorhandene Ports aus .env bleiben erhalten"
seed_ct
/bin/sed -i 's/^UI_PORT=.*/UI_PORT=4011/' "$ENV_PATH"
/bin/sed -i 's/^API_PORT=.*/API_PORT=4012/' "$ENV_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fcontains "$COMPOSE_PATH" '"4011:80"'
assert_fcontains "$COMPOSE_PATH" '"4012:3001"'
assert_out "http://$CT_IP:4011"

t "--update: CPU_PATCH=0 aus .env wird respektiert (kein Patch)"
seed_ct
/bin/sed -i 's/^CPU_PATCH=.*/CPU_PATCH=0/' "$ENV_PATH"
rm -f "$PATCH_PATH"
ec=$(run_installer --update); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" '^CPU_PATCH=0$'
assert_no_fcontains "$COMPOSE_PATH" "./patches/server.js:/app/server.js:ro"
assert_out "CPU-Patch deaktiviert"

t "--update: CPU_PATCH=1 aus .env stellt Patch nach --no-cpu-patch wieder her"
seed_ct
/bin/sed -i 's/^CPU_PATCH=.*/CPU_PATCH=0/' "$ENV_PATH"
ec=$(run_installer --update --cpu-patch); assert_exit 0 "$ec"
assert_fregex "$ENV_PATH" '^CPU_PATCH=1$'
assert_fcontains "$COMPOSE_PATH" "./patches/server.js:/app/server.js:ro"
assert_file "$PATCH_PATH"

t "--update ohne CT → die() mit Install-Hinweis"
reset_state
ec=$(run_installer --update); assert_exit 1 "$ec"
assert_out "Kein Container mit Hostname 'timelapse-creator' gefunden"
assert_out "Erst installieren"

# ════════════════ D. Uninstall ════════════════
t "--uninstall --yes: CT stoppen + löschen"
seed_ct
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_calls 1 "pct stop 200"
assert_calls 1 "pct destroy 200 --purge"
assert_no_out "200 running timelapse-creator"
if /bin/grep -q "200" "$HS/ct_list" 2>/dev/null; then fail "CT noch in ct_list"
else pass "CT aus ct_list entfernt"; fi

t "--uninstall ohne CT → nichts zu tun (exit 0)"
reset_state
ec=$(run_installer --uninstall --yes); assert_exit 0 "$ec"
assert_out "nichts zu tun"

t "--uninstall ohne --yes, stdin 'nein' → Abbruch, CT bleibt"
seed_ct
ec=$(run_installer_stdin "nein" --uninstall); assert_exit 0 "$ec"
assert_out "Abgebrochen – nichts gelöscht"
assert_calls 0 "pct destroy 200"

t "--uninstall ohne --yes, kein stdin → die() mit --yes-Hinweis"
seed_ct
ec=$(run_installer_devnull --uninstall); assert_exit 1 "$ec"
assert_out "Keine Bestätigung erhalten"
assert_out "--uninstall --yes"

# ════════════════ E. Status ════════════════
t "--status (laufend): Service, Stack, Version, Ports, Patch, URLs"
seed_ct
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container:  200 (running) – timelapse-creator"
assert_out "Service:   timelapse-creator läuft (systemctl is-active)"
assert_out "Stack:     backend running frontend running"
assert_out "Version:   v1.1.0"
assert_out "Web-Port:  3011"
assert_out "API-Port:  3001"
assert_out "CPU-Patch: aktiv (Software libx264/Decoding)"
assert_out "Web-UI:    http://10.120.5.42:3011  (HTTP 200)"
assert_out "API-Health: http://10.120.5.42:3001/health (HTTP 200)"

t "--status: CPU_PATCH=0 → Warnung"
seed_ct
/bin/sed -i 's/^CPU_PATCH=.*/CPU_PATCH=0/' "$ENV_PATH"
rm -f "$PATCH_PATH"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "CPU-Patch: AUS (Original-Image; braucht NVIDIA/CUDA)"

t "--status: Host_curl_fail → Warnung mit HTTP 000"
seed_ct
touch "$HS/host_curl_fail"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "HTTP-Code 000 von http://10.120.5.42:3011"

t "--status: gestoppter CT → Start-Hinweis, keine falschen Fehler"
seed_ct
echo "stopped" > "$HS/ct_200.status"
/bin/sed -i 's/^200 running/200 stopped/' "$HS/ct_list"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "nicht gestartet (stopped)"
assert_out "Starten:    pct start 200"

t "--status ohne CT → Hinweis + Install-Befehl (exit 0)"
reset_state
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Kein Container mit Hostname 'timelapse-creator' gefunden"

# ════════════════ Zusammenfassung ════════════════
echo "════════════════════════════════════════════════════════════"
echo " Ergebnis: $PASSED bestanden, $FAILED fehlgeschlagen"
echo "════════════════════════════════════════════════════════════"
if [[ "$FAILED" -gt 0 ]]; then
    KEEP=1
    echo "(Behalten für Fehlersuche: $MK)"
    exit 1
fi
exit 0
