#!/bin/bash
# =============================================================================
# Caribou Mission Planner Service - Installer (Caribou System Unit)
# =============================================================================
#
# Installs mission-planner.service on the Caribou CM5. It executes the Hub's
# Mission Planner jobs on the flight controller: upload (mission + fence +
# rally, verified by read-back), arm, start (only an armed vehicle holding the
# exact plan), pause and RTL.
#
# OPTIONAL and PARALLEL to csu.service, like the Logs & OTA and camera stacks:
# telemetry is unaffected if this service is removed or broken.
#
# Prerequisites:
#   - bootstrap_drone.sh (Caribou-System-Unit) has run: Tailscale joined,
#     ~/caribou-csu.env holds DRONE_ID + API_KEY
#   - The Pixhawk pushes a THIRD MAVLink stream to the CM5 for this service
#     (csu.service holds :14540, logs-ota :14550). Default: udpin://0.0.0.0:14560
#     via NET_P3_TYPE=2, NET_P3_PORT=14560, NET_P3_IP0..3 = the CM5 (.15).
#   - ArduCopter AUTO_OPTIONS includes 2 (bit 1, "allow takeoff without
#     raising throttle"; Hub-started missions need it) and the operator starts
#     within DISARM_DELAY seconds of arming.
#
# The service gets its own venv (~/caribou-mission/.venv) with mavsdk==3.17.4
# pinned, so it never changes the MAVSDK version csu.service runs on.
#
# Usage:
#   sudo ./install_mission_planner.sh                 # interactive
#   sudo HUB_URL=http://hub.tailnet.ts.net:3000 CARIBOU_NONINTERACTIVE=1 \
#        ./install_mission_planner.sh                 # unattended
#   sudo ./install_mission_planner.sh --no-start
#   sudo ./install_mission_planner.sh --uninstall
# =============================================================================

set -euo pipefail

SERVICE_NAME="mission-planner"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NO_START=false
UNINSTALL=false

for arg in "$@"; do
    case "$arg" in
        --no-start) NO_START=true ;;
        --uninstall) UNINSTALL=true ;;
        -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root: sudo $0" >&2
    exit 1
fi

NONINTERACTIVE="${CARIBOU_NONINTERACTIVE:-0}"
[ -t 0 ] || NONINTERACTIVE=1

# ask VAR "Prompt" default  -> prompt on a TTY, else take the default silently.
ask() {
    local var="$1" prompt="$2" default="${3:-}" reply=""
    if [ "$NONINTERACTIVE" != "1" ]; then
        read -r -p "  ${prompt} [${default}]: " reply || true
    fi
    printf -v "$var" '%s' "${reply:-$default}"
}

if [ "$UNINSTALL" = true ]; then
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    rm -f "$SERVICE_FILE"
    systemctl daemon-reload
    echo "mission-planner.service removed. ~/caribou-mission and ~/caribou-mission.env were kept."
    exit 0
fi

for required in mission_planner.py companion_config.py installer_support.py companion-config.example requirements-mission.txt; do
    if [ ! -f "$SCRIPT_DIR/$required" ]; then
        echo "Missing $required next to this installer. Fetch the complete set from the Hub" >&2
        echo "(GET <hub>/companion/manifest.json, then /companion/files/<name>) or the repo." >&2
        exit 2
    fi
done

echo "========================================"
echo " Caribou Hub - Mission Planner Installer"
echo "========================================"

SUDO_INVOKER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"
ask SERVICE_USER "Service user" "$SUDO_INVOKER"
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    echo "User '$SERVICE_USER' does not exist" >&2
    exit 1
fi
USER_HOME="$(getent passwd "$SERVICE_USER" | cut -d: -f6)"
CSU_ENV_FILE="$USER_HOME/caribou-csu.env"
LOGS_OTA_ENV="$USER_HOME/caribou-logs-ota.env"
MISSION_ENV="$USER_HOME/caribou-mission.env"
INSTALL_DIR="$USER_HOME/caribou-mission"

if [ ! -f "$CSU_ENV_FILE" ] || ! grep -qE '^DRONE_ID=.+' "$CSU_ENV_FILE" || ! grep -qE '^API_KEY=.+' "$CSU_ENV_FILE"; then
    echo "$CSU_ENV_FILE with DRONE_ID and API_KEY is required (run Caribou-System-Unit's bootstrap_drone.sh first)." >&2
    exit 1
fi
DRONE_ID="$(grep -E '^DRONE_ID=' "$CSU_ENV_FILE" | tail -1 | cut -d= -f2-)"

# Previous answers, then the Logs & OTA stack's Hub URL, are the defaults.
env_value() { [ -f "$1" ] && grep -E "^$2=" "$1" | tail -1 | cut -d= -f2- || true; }
DEFAULT_HUB_URL="${HUB_URL:-$(env_value "$MISSION_ENV" HUB_URL)}"
DEFAULT_HUB_URL="${DEFAULT_HUB_URL:-$(env_value "$LOGS_OTA_ENV" HUB_URL)}"
DEFAULT_LINK="${MISSION_FC_CONNECTION:-$(env_value "$MISSION_ENV" MISSION_FC_CONNECTION)}"
DEFAULT_LINK="${DEFAULT_LINK:-udpin://0.0.0.0:14560}"
DEFAULT_POLL="${MISSION_POLL_INTERVAL:-$(env_value "$MISSION_ENV" MISSION_POLL_INTERVAL)}"
DEFAULT_POLL="${DEFAULT_POLL:-1}"

echo
echo "  Drone ID (from caribou-csu.env): $DRONE_ID"
ask HUB_URL "Caribou Hub URL (Drone Configuration -> Hub Base URL)" "$DEFAULT_HUB_URL"
HUB_URL="${HUB_URL%/}"
if [ -z "$HUB_URL" ]; then
    echo "HUB_URL is required." >&2
    exit 1
fi
echo
echo "  The mission service needs its own MAVLink link to the FC."
echo "  csu.service uses udpin://0.0.0.0:14540 and logs-ota udpin://0.0.0.0:14550."
ask MISSION_FC_CONNECTION "Mission FC connection" "$DEFAULT_LINK"
ask MISSION_POLL_INTERVAL "Job poll interval (seconds, 0.5-30)" "$DEFAULT_POLL"
for taken in "udpin://0.0.0.0:14540" "$(env_value "$LOGS_OTA_ENV" FC_CONNECTION)"; do
    if [ -n "$taken" ] && [ "$MISSION_FC_CONNECTION" = "$taken" ]; then
        echo "MISSION_FC_CONNECTION $MISSION_FC_CONNECTION is already used by another service." >&2
        exit 1
    fi
done

# Plain HTTP only to a tailnet/private Hub (WireGuard or the drone subnet
# protects the path); never to a public host.
ALLOW_INSECURE_HUB=false
case "$HUB_URL" in
    https://*) ;;
    http://*)
        HUB_HOST="${HUB_URL#http://}"; HUB_HOST="${HUB_HOST%%[:/]*}"
        if [[ "$HUB_HOST" == *.ts.net || "$HUB_HOST" =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. || \
              "$HUB_HOST" =~ ^10\. || "$HUB_HOST" =~ ^192\.168\. || "$HUB_HOST" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]]; then
            ALLOW_INSECURE_HUB=true
        else
            echo "Refusing plain HTTP to a public Hub address ($HUB_HOST). Use the Hub's tailnet address or HTTPS." >&2
            exit 1
        fi ;;
    *) echo "HUB_URL must start with http:// or https://" >&2; exit 1 ;;
esac

echo
echo "  Service user:  $SERVICE_USER"
echo "  Install dir:   $INSTALL_DIR"
echo "  Hub URL:       $HUB_URL"
echo "  FC link:       $MISSION_FC_CONNECTION"
echo "  Poll interval: ${MISSION_POLL_INTERVAL}s"
if [ "$NONINTERACTIVE" != "1" ]; then
    read -r -p "  Proceed? [Y/n]: " CONFIRM || true
    [[ "${CONFIRM:-Y}" =~ ^[Yy] ]] || { echo "Aborted."; exit 0; }
fi

echo "[1/5] Staging service files in $INSTALL_DIR"
install -d -m 0755 -o "$SERVICE_USER" -g "$SERVICE_USER" "$INSTALL_DIR"
for f in mission_planner.py companion_config.py installer_support.py companion-config.example requirements-mission.txt; do
    if [ "$SCRIPT_DIR" != "$INSTALL_DIR" ]; then
        install -m 0644 -o "$SERVICE_USER" -g "$SERVICE_USER" "$SCRIPT_DIR/$f" "$INSTALL_DIR/$f"
    fi
done

echo "[2/5] Python venv with pinned MAVSDK 3.17.4"
if ! python3 -c 'import venv, ensurepip' >/dev/null 2>&1; then
    apt-get install -y python3-venv
fi
VENV="$INSTALL_DIR/.venv"
[ -x "$VENV/bin/python3" ] || runuser -u "$SERVICE_USER" -- python3 -m venv "$VENV"
runuser -u "$SERVICE_USER" -- "$VENV/bin/pip" install -q --upgrade pip
runuser -u "$SERVICE_USER" -- "$VENV/bin/pip" install -q -r "$INSTALL_DIR/requirements-mission.txt"
PYTHON="$VENV/bin/python3"

echo "[3/5] Writing $MISSION_ENV (0600)"
install -m 0600 -o "$SERVICE_USER" -g "$SERVICE_USER" /dev/null "$MISSION_ENV"
cat > "$MISSION_ENV" <<EOF
HUB_URL=${HUB_URL}
MISSION_FC_CONNECTION=${MISSION_FC_CONNECTION}
MISSION_POLL_INTERVAL=${MISSION_POLL_INTERVAL}
ALLOW_INSECURE_HUB=${ALLOW_INSECURE_HUB}
EOF

echo "[4/5] Offline configuration + MAVSDK API check (as $SERVICE_USER)"
# Merge both env files into one private temp file so secrets never appear on a
# command line; installer_support.py service-run loads it literally.
CHECK_ENV="$(mktemp)"
trap 'rm -f -- "$CHECK_ENV"' EXIT
cat "$CSU_ENV_FILE" "$MISSION_ENV" > "$CHECK_ENV"
chown "$SERVICE_USER:$SERVICE_USER" "$CHECK_ENV"; chmod 0600 "$CHECK_ENV"
runuser -u "$SERVICE_USER" -- "$PYTHON" -s "$INSTALL_DIR/installer_support.py" service-run "$CHECK_ENV" \
    "$PYTHON" -s "$INSTALL_DIR/mission_planner.py" --check

echo "[5/5] systemd unit"
cat > "$SERVICE_FILE" <<UNIT
[Unit]
Description=Caribou Hub - Mission Planner (executes Hub mission jobs on the FC)
Documentation=https://github.com/Pan-Robotics/Arrow-Caribou-Hub
After=network-online.target csu.service
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=${CSU_ENV_FILE}
EnvironmentFile=${MISSION_ENV}
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONNOUSERSITE=1
ExecStart=${PYTHON} -s ${INSTALL_DIR}/mission_planner.py
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=mission-planner
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
if [ "$NO_START" = true ]; then
    echo "Installed but not started (--no-start). Start with: sudo systemctl enable --now $SERVICE_NAME"
else
    systemctl enable "$SERVICE_NAME.service" >/dev/null 2>&1
    systemctl restart "$SERVICE_NAME.service"
    sleep 2
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        echo "  $SERVICE_NAME.service: active"
    else
        echo "  $SERVICE_NAME.service did not become active: sudo journalctl -u $SERVICE_NAME -n 30 --no-pager"
    fi
fi

echo
echo "FC parameters (one-time, via your GCS):"
echo "  NET_P3_TYPE=2  NET_P3_PORT=14560  NET_P3_IP0..3 = this CM5 (192.168.144.15)"
echo "  AUTO_OPTIONS must include 2 (allow takeoff in AUTO without raising throttle)"
echo "Logs: sudo journalctl -u $SERVICE_NAME -f"
