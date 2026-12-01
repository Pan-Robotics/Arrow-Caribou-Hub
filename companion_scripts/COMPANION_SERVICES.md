# Caribou Hub — Companion Services Reference

**Version:** December 2026
**Author:** Pan Robotics

This document covers all Python companion scripts, systemd services, and install scripts that run on the Raspberry Pi companion computer. Each service handles a specific data pipeline between the drone hardware and the Caribou Hub web server.

---

## Service Inventory

| Service Name | Script | Systemd Unit | Install Script | Purpose |
|---|---|---|---|---|
| Hub Client | `raspberry_pi_client.py` | `caribou-hub-client.service` | `install_hub_client.sh` | Job polling, file delivery, config updates |
| Telemetry Forwarder | `telemetry_forwarder.py` | `telemetry-forwarder.service` | `install_telemetry_forwarder.sh` | MAVLink + UAVCAN telemetry relay |
| Logs & OTA | `logs_ota_service.py` | `logs-ota.service` | `install_logs_ota.sh` | FC log download, OTA firmware flash, diagnostics, remote log streaming |
| Camera Stream | `camera_stream_service.py` | `camera-stream.service` | `install_camera_services.sh` | go2rtc lifecycle management, Tailscale funnel, Hub stream registration with heartbeat |
| HubLink *(reference, Phase B)* | `hublink_service.py` | — | — | Drone-side tailnet **WebSocket stream service**: the Hub pulls telemetry from it and (holding the single-writer **control lease**) sends commands — inverts the push forwarder. Reference impl; productionised when System Unit V1 lands. See [Caribou_Drone_Stream_Protocol.md](../docs/architecture/Caribou_Drone_Stream_Protocol.md) |
| Mission Planner | `mission_planner.py` | `mission-planner.service` | `install_mission_planner.sh` | Executes Hub Mission Planner jobs on the FC: upload (mission + fence + rally, read-back verified), arm, start, pause, RTL. See [§4a](#4a-mission-planner-mission_plannerpy) |

The first four services are the current production (push) data path — they POST to
the Hub. **HubLink** is the Tailscale Phase B pull counterpart: the Hub opens an
outbound connection to it instead (see the protocol doc). They coexist; a drone's
`ingestMode` (`push`/`pull`) selects which is active.

All services are designed to run as the `alexd` user (configurable during install), auto-restart on failure, and log to journald for remote streaming via the Logs & OTA app.

---

## 1. Hub Client (`raspberry_pi_client.py`)

### Overview

A polling-based job queue client that enables two-way communication between the Caribou Hub web UI and the Raspberry Pi. The Hub creates jobs (file uploads, config changes, service restarts), and the Pi client polls for pending jobs, executes them, and reports completion. Job acknowledgement uses a **mutex lock** with a companion identifier to prevent double-execution when multiple companions poll the same drone.

### Job Types

| Job Type | Description |
|---|---|
| `upload_file` | Download a file from local storage to a target path on the Pi; supports gzip compression for Python files |
| `update_config` | Write a JSON configuration object to a specified file path |
| `restart_service` | Restart a systemd service on the Pi |

### CLI Arguments

```
--server         Caribou Hub server URL (required)
--drone-id       Unique identifier for this drone (required)
--api-key        API key for authentication (required)
--poll-interval  How often to poll for jobs in seconds (default: 5)
--companion-id   Unique companion identifier for mutex locking (default: hub_client@<hostname>)
--debug          Enable debug logging
```

### Installation

```bash
chmod +x install_hub_client.sh
./install_hub_client.sh
```

The installer prompts for the Hub URL, drone ID, and API key, then creates `forwarder.env`, copies the script, and sets up the systemd service.

### Configuration

All configuration is stored in `/home/alexd/caribou/forwarder.env`:

```bash
WEB_SERVER_URL=https://your-caribou-hub.com
API_KEY=your-api-key-here
DRONE_ID=caribou_001
```

### Workflow

1. Web UI creates a job via `droneJobs.createJob` tRPC mutation
2. Pi client polls `droneJobs.getPendingJobs` every 5 seconds
3. Pi acknowledges the job with mutex lock (`droneJobs.acknowledgeJob` + `lockedBy` companion ID)
4. If the job is already locked by another companion, the client skips it
5. Pi executes the job (download file, write config, restart service)
6. Pi reports completion or failure (`droneJobs.completeJob`)
7. Web UI shows updated job status in the Drone Configuration page

---

## 2. Telemetry Forwarder (`telemetry_forwarder.py`)

### Overview

A multi-threaded telemetry relay that reads MAVLink data from the flight controller via MAVSDK and optionally reads UAVCAN battery data via DroneCAN. Telemetry is POSTed to the Hub's REST endpoint at a configurable rate.

### Data Sources

| Source | Protocol | Data |
|---|---|---|
| Flight Controller | MAVLink via MAVSDK | Attitude (roll, pitch, yaw), position (lat, lon, alt), GPS (fix type, satellites), FC battery (voltage, current, remaining) |
| UAVCAN Battery | DroneCAN via CAN bus | Voltage, current, remaining percentage, temperature |

### CLI Arguments

```
--hub-url          Caribou Hub server URL (from env: WEB_SERVER_URL)
--api-key          API key for authentication (from env: API_KEY)
--drone-id         Drone identifier (from env: DRONE_ID)
--mavlink-url      MAVSDK connection URL (from env: MAVLINK_URL, default: serial:///dev/ttyAMA1:921600)
--can-interface    CAN interface for DroneCAN (from env: CAN_INTERFACE, optional)
--update-rate      Telemetry update rate in Hz (from env: UPDATE_RATE, default: 2)
--debug            Enable debug logging
```

### Installation

```bash
chmod +x install_telemetry_forwarder.sh
sudo ./install_telemetry_forwarder.sh
```

The installer prompts for the MAVLink connection URL (serial or UDP), optional UAVCAN battery monitoring (CAN interface), and update rate. It installs `mavsdk`, `aiohttp`, and optionally `dronecan`, then creates the systemd service.

### Configuration

All configuration is stored in `/home/alexd/caribou/forwarder.env`:

```bash
WEB_SERVER_URL=https://your-caribou-hub.com
API_KEY=your-api-key-here
DRONE_ID=caribou_001
MAVLINK_URL=serial:///dev/ttyAMA1:921600
CAN_INTERFACE=can0          # Optional, for UAVCAN battery
UPDATE_RATE=2               # Hz
```

### REST Endpoint

`POST /api/rest/telemetry/ingest` with JSON body containing `api_key`, `drone_id`, and telemetry fields (attitude, position, gps, battery, uavcan_battery).

### DroneCAN node

The forwarder joins the bus as node `UAVCAN_NODE_ID` (default **111**, reserved
for it) and advertises `MODE_OPERATIONAL`. PyDroneCAN otherwise reports
`MODE_INITIALIZATION` forever, which ArduPilot treats as unhealthy
(`PreArm: DroneCAN: Node 111 unhealthy!` blocks arming). An ID that collides
with a per-arm BMS (10–15) or ESC (20–25) node is refused.

---

## 3. Logs & OTA Service (`logs_ota_service.py`)

### Overview

A comprehensive companion service that bridges the flight controller and the Hub for five functions: FC log background sync, FC log management, OTA firmware updates, system diagnostics, and remote log streaming. The primary FC log access path uses HTTP via the ArduPilot [`net_webserver.lua`](https://github.com/ArduPilot/ardupilot/blob/master/libraries/AP_Scripting/applets/net_webserver.lua) applet (a Lua scripting applet that serves the FC's SD card over HTTP on port 8080), with MAVSDK/MAVFTP retained as a fallback. Socket.IO handles real-time bidirectional data.

**Security features:** SHA-256 artefact integrity verification before firmware flash, mutex-locked job acknowledgement, automatic artefact cleanup after flash, and superuser permission checks at startup.

### Features

| Feature | Description |
|---|---|
| FC Log Background Sync | `FCLogSyncer` class runs a 60-second background loop (only when drone is disarmed) that parses the HTML directory listing from `net_webserver.lua` at `/mnt/APM/LOGS/`, compares against a local JSON manifest, and downloads new/changed files using `If-Modified-Since` headers to `/var/lib/caribou/fc_logs/` |
| FC Log Scan | Three-tier resolution: local cache (instant) → HTTP listing from FC `net_webserver.lua` (primary) → MAVFTP fallback |
| FC Log Download | Three-tier resolution: local cache → HTTP download from FC `net_webserver.lua` (primary, also caches locally) → MAVFTP fallback. Upload to the Hub's local storage via multipart form-data (preferred, ~33% faster) with base64 JSON fallback |
| OTA Firmware Flash | Download firmware from the Hub's local storage, **verify SHA-256 hash**, **extract git hash** from `.abin` header, serve via HTTP for FC pull (Approach C via `firmware_puller.lua`), MAVLink reboot, poll FC webserver, **verify firmware version** via `AUTOPILOT_VERSION` git hash comparison, **clean up temp file** |
| System Diagnostics | Collect CPU, memory, disk, temperature, network, and systemd service status every 10 seconds |
| Remote Log Streaming | Stream journalctl output from any companion service to the browser in real-time |

### Job Types

| Job Type | Trigger | Description |
|---|---|---|
| `scan_fc_logs` | FC Logs tab → "Scan FC Logs" button | Reads from local cache first (instant); on-demand HTTP listing from FC `net_webserver.lua` if cache is stale; MAVFTP fallback if web server unreachable |
| `download_fc_log` | FC Logs tab → download button on a log row | Serves from local cache first; on-demand HTTP download from FC `net_webserver.lua` (also caches locally); MAVFTP fallback. Uploads via multipart form-data to `fc-upload-multipart` (preferred), falls back to base64 JSON `fc-upload` if unavailable |
| `flash_firmware` | OTA tab → "Flash to FC" button | Downloads firmware from local storage, **verifies SHA-256 hash**, extracts git hash from `.abin` header, serves via HTTP for FC pull (Approach C), sends MAVLink reboot, waits for FC webserver, **verifies firmware version** via `AUTOPILOT_VERSION`, cleans up temp file |

### CLI Arguments

```
--hub-url          Caribou Hub server URL (required)
--api-key          API key for authentication (required)
--drone-id         Drone identifier (required)
--fc-connection    MAVSDK connection URL (default: serial:///dev/ttyAMA1:921600)
--fc-webserver-url ArduPilot net_webserver.lua URL (default: http://192.168.144.10:8080)
--log-store-dir    Local directory for cached FC log files (default: /var/lib/caribou/fc_logs/)
--poll-interval    Job polling interval in seconds (default: 5)
--diag-interval    Diagnostics reporting interval in seconds (default: 10)
--no-fc            Run without flight controller connection (diagnostics + log streaming only)
--allow-non-root   Allow running as non-root (some features may not work)
--debug            Enable debug logging
```

### Installation

```bash
chmod +x install_logs_ota.sh
sudo ./install_logs_ota.sh
```

The installer prompts for the FC connection type (serial, UDP, or no-FC mode) and permission level (run as root for full functionality, or as service user with group membership). It installs `mavsdk`, `aiohttp`, `psutil`, and `python-socketio`, then creates the systemd service with security hardening (`ProtectSystem=strict`, `PrivateTmp=true`, `NoNewPrivileges=true`).

### Monitored Services

The diagnostics collector checks the status of these systemd services:

- `telemetry-forwarder.service`
- `logs-ota.service`
- `camera-stream.service`
- `caribou-hub-client.service`
- `go2rtc.service`
- `tailscale-funnel.service`

### Class Structure

| Class | Responsibility |
|---|---|
| `HubClient` | REST + tRPC communication with the Hub server |
| `MavFtpClient` | MAVSDK FTP operations (list, download, upload, exists, remove) |
| `FCLogSyncer` | Background HTTP sync from FC `net_webserver.lua` to local cache; HTML directory parsing, incremental download with `If-Modified-Since`, JSON manifest tracking |
| `LogsOtaJobHandler` | Implements scan, download, and flash job handlers. Log operations use three-tier resolution (cache → HTTP → MAVFTP). Flash uses Approach C (FC HTTP pull + MAVLink reboot + `AUTOPILOT_VERSION` verification) |
| `DiagnosticsCollector` | System health metrics via psutil + systemctl |
| `RemoteLogStreamer` | Manages journalctl subprocess streams via Socket.IO |
| `LogsOtaService` | Main orchestrator — FC connection, job polling, diagnostics loop, FC log background sync |

---

## 4. Camera Stream Service (`camera_stream_service.py`)

### Overview

A generic camera streaming service that manages go2rtc for a single RTSP camera source, exposes it via Tailscale Funnel, and registers the WHEP URL with the Caribou Hub for browser-based WebRTC playback. The service is entirely camera-agnostic — it works with any device that provides an RTSP stream.

### Architecture

```
Any RTSP Camera ──RTSP──▶ go2rtc ──WebRTC──▶ Browser
                          (port 1984)    (peer-to-peer UDP)
                              │
                     Tailscale Funnel
                     (HTTPS signaling only)
```

Video flows peer-to-peer via WebRTC. Only the SDP signaling goes through the Tailscale funnel and the Hub's WHEP proxy. No video is proxied through the Hub.

### CLI Arguments

```
--rtsp-url         RTSP source URL (required, e.g., rtsp://192.168.1.100:8554/stream)
--hub-url          Caribou Hub server URL (from env: WEB_SERVER_URL)
--drone-id         Drone identifier (from env: DRONE_ID)
--api-key          API key for authentication (from env: API_KEY)
--api-port         go2rtc API port (default: 1984)
--webrtc-port      go2rtc WebRTC port (default: 8555)
--funnel-port      Tailscale funnel port (default: 443)
--public-url       Override auto-detected Tailscale URL
--skip-funnel      Skip Tailscale funnel setup (use for LAN-only access)
--debug            Enable debug logging
```

### Class: `WebRTCStreamingService`

| Method | Description |
|---|---|
| `_start_go2rtc()` | Write YAML config, start go2rtc subprocess, wait for startup |
| `_stop_go2rtc()` | Graceful SIGTERM → 5s timeout → SIGKILL |
| `_check_stream_health()` | Poll `/api/streams` for active producers on the `camera` stream |
| `_detect_webrtc_url()` | Build WHEP URL from Tailscale hostname or `--public-url` override |
| `_register_stream()` | POST WHEP URL to Hub's `/api/rest/camera/stream-register` |
| `_unregister_stream()` | POST to Hub's `/api/rest/camera/stream-unregister` on shutdown |
| `run()` | Main loop: start go2rtc → detect URL → register → health monitor with 5-min heartbeat |

### Hub Registration

The service registers its WHEP URL with the Hub on startup and re-registers every 5 minutes as a heartbeat. The registration payload includes:

```json
{
  "api_key": "<drone-api-key>",
  "drone_id": "<drone-id>",
  "whep_url": "https://<tailscale-hostname>/api/webrtc?src=camera"
}
```

On graceful shutdown (SIGTERM/SIGINT), the service sends an unregister request so the Hub immediately removes the stream URL.

### Installation

```bash
chmod +x install_camera_services.sh
sudo ./install_camera_services.sh
```

The installer handles go2rtc binary installation (auto-detects ARM64/ARMv7/AMD64), Tailscale authentication and funnel setup, RTSP URL configuration, environment file creation, and all three systemd services.

### Camera Systemd Services

| Service | Description | Dependencies |
|---|---|---|
| `go2rtc.service` | RTSP → WebRTC streaming server | network-online |
| `tailscale-funnel.service` | Exposes go2rtc API to internet | tailscaled, go2rtc |
| `camera-stream.service` | Stream manager + Hub registration with heartbeat | go2rtc, tailscale-funnel |

Startup order: `go2rtc` → `tailscale-funnel` → `camera-stream`

### Network Configuration

| Service | Port | Protocol | Scope |
|---|---|---|---|
| go2rtc API | 1984 | HTTP | localhost |
| go2rtc WebRTC | 8555 | UDP | 0.0.0.0 (for ICE) |
| Tailscale Funnel | 443 | HTTPS | Public internet |

---

## 4a. Mission Planner (`mission_planner.py`)

### Overview

Executes the Hub's Mission Planner jobs on the flight controller with the
legacy MAVSDK 3.17.4 `mission_raw` API. The Hub compiles every MAVLink item
(`shared/mission/plan.ts`); this service bounds-checks, numbers and writes them.

| Job | Behaviour |
|---|---|
| `upload_mission` | Writes the mission, fence and rally stores, then reads the mission back and confirms the FC holds exactly what was sent |
| `arm_vehicle` | Arms (FC pre-arm checks still apply) |
| `start_mission` | Re-reads the FC mission, refuses unless it is the plan being started and the vehicle is armed, then switches to AUTO |
| `pause_mission` | Hold position (priority) |
| `rtl` | Return to launch (priority; cancels an upload in progress) |

Flight actions expire on the Hub within 15 s and are never retried, so a
command that sat in a queue cannot fire late. Pause and RTL are claimed as soon
as they are seen, even during an upload; other jobs run one at a time.

### Installation (Caribou System Unit)

Optional and parallel to `csu.service`, like the Logs & OTA and camera stacks:

```bash
sudo ./install_mission_planner.sh            # or CARIBOU_NONINTERACTIVE=1 HUB_URL=... for unattended
sudo ./install_mission_planner.sh --uninstall
```

- Inherits `DRONE_ID` / `API_KEY` from `~/caribou-csu.env`; writes
  `~/caribou-mission.env` (mode 0600) with `HUB_URL`, `MISSION_FC_CONNECTION`,
  `MISSION_POLL_INTERVAL`, `ALLOW_INSECURE_HUB`.
- Own venv at `~/caribou-mission/.venv` with `mavsdk==3.17.4` pinned
  (`requirements-mission.txt`); the CSU venv is never changed.
- Plain HTTP is accepted only to a tailnet/private Hub address; a public HTTP
  Hub is refused.
- Runs `mission_planner.py --check` as the service user before installing the unit.

### FC prerequisites

| Parameter | Value | Why |
|---|---|---|
| `NET_P3_TYPE` / `NET_P3_PORT` / `NET_P3_IP0..3` | `2` / `14560` / the CM5 (`192.168.144.15`) | A MAVLink link no other service holds (csu `:14540`, logs-ota `:14550`) |
| `AUTO_OPTIONS` | includes `2` | Take off in AUTO without raising throttle |
| `DISARM_DELAY` | as configured | Start the mission within this many seconds of arming |

**Status:** tested against a simulated FC only; bench-test on a real Caribou before field use.

---

## 5. Deployment

### Prerequisites

All companion scripts require Python 3.7+ on the Raspberry Pi. Each install script handles its own dependencies.

### Recommended Install Order

1. **Hub Client** — required for all job-based operations
2. **Telemetry Forwarder** — required for live flight telemetry
3. **Camera Stream** — required for video streaming
4. **Logs & OTA** — required for FC log management, firmware updates, and diagnostics

### Copying Files to the Pi

```bash
# Copy all companion scripts to the Pi
scp companion_scripts/*.py companion_scripts/*.sh companion_scripts/*.service \
    alexd@your-pi-ip:/home/alexd/

# SSH in and run the install scripts
ssh alexd@your-pi-ip
```

### Service Management

```bash
# Check status of all services
sudo systemctl status caribou-hub-client telemetry-forwarder logs-ota \
    camera-stream go2rtc tailscale-funnel

# View live logs for a specific service
sudo journalctl -u camera-stream -f

# Restart a service
sudo systemctl restart telemetry-forwarder

# Stop all Caribou services
sudo systemctl stop caribou-hub-client telemetry-forwarder logs-ota \
    camera-stream tailscale-funnel go2rtc
```

### Updating a Script

```bash
# Stop the service
sudo systemctl stop camera-stream

# Copy the new version
scp camera_stream_service.py alexd@your-pi-ip:/home/alexd/caribou/

# Restart
sudo systemctl start camera-stream

# Verify
sudo journalctl -u camera-stream -f
```

---

## 6. Troubleshooting

### Service Won't Start

```bash
# Check Python version (must be 3.7+)
python3 --version

# Check if required packages are installed
python3 -c "import mavsdk; import aiohttp; import psutil; print('OK')"

# Check service logs for the specific error
sudo journalctl -u <service-name> -n 50 --no-pager
```

### Can't Connect to Hub

```bash
# Test network connectivity
curl -I https://your-caribou-hub.com

# Verify forwarder.env
cat /home/alexd/caribou/forwarder.env

# Ensure WEB_SERVER_URL is the base URL (no trailing /api/rest/...)
# Ensure API_KEY matches the drone's key in the Caribou Hub web UI
```

### FC Connection Fails (Logs & OTA / Telemetry)

```bash
# Check serial port exists
ls -la /dev/ttyAMA1

# Check serial port permissions
sudo usermod -a -G dialout alexd

# Test with MAVSDK directly
python3 -c "
import asyncio
from mavsdk import System
async def test():
    drone = System()
    await drone.connect(system_address='serial:///dev/ttyAMA1:921600')
    print('Connected')
asyncio.run(test())
"
```

### No Video in Browser

```bash
# Check go2rtc is running
sudo systemctl status go2rtc
curl http://localhost:1984/api/streams

# Check Tailscale funnel
tailscale funnel status

# Check stream registration
sudo journalctl -u camera-stream -f
```

---

## 7. Security

All services follow these security practices:

- **Mutex-locked job acknowledgement:** Both `raspberry_pi_client.py` and `logs_ota_service.py` send a `lockedBy` companion identifier when acknowledging jobs. The server uses an atomic compare-and-swap (only update if status is still `pending`) to prevent double-execution.
- **SHA-256 artefact integrity:** Firmware uploads are hashed server-side at upload time. The companion verifies the hash after downloading from local storage and before flashing to the flight controller. A mismatch aborts the flash with a `hash_verification_failed` error.
- **Artefact cleanup:** Downloaded firmware temp files are deleted in a `finally` block after flash completes or fails, preventing stale artefacts from accumulating on the Pi.
- **Job timeout reaper:** The Hub server runs a 60-second interval reaper that resets stuck `in_progress` jobs back to `pending` (with retry counting) or marks them as permanently failed after `maxRetries` is exceeded.
- **Job expiry:** Pending jobs with an `expiresAt` timestamp are automatically expired by the reaper if they are never picked up.
- **Superuser check:** `logs_ota_service.py` warns at startup if not running as root (needed for journalctl, systemctl, serial port access). Use `--allow-non-root` to suppress.
- **Systemd hardening:** Install scripts configure `ProtectSystem=strict`, `PrivateTmp=true`, `NoNewPrivileges=true`, and restricted `ReadWritePaths`.
- **Environment file permissions:** Camera stream installer sets `forwarder.env` to `chmod 600` (owner-only read/write).
- API keys are stored in `forwarder.env` with restricted file permissions.
- All Hub communication uses HTTPS.
- API keys should be rotated regularly via the Caribou Hub web UI.
