# Caribou Hub

**Heavy Cargo & Agriculture UAV Ground Station**

Caribou Hub is a local-first, self-contained ground station for managing unmanned aerial vehicle data pipelines. It aggregates real-time sensor streams, post-flight analytics, drone configuration, over-the-air firmware updates, and a developer-extensible app framework into a single-page application. The platform follows a **hub-and-spoke model**: a persistent sidebar provides instant access to any installed application, while a pluggable App Builder allows developers to create new data pipeline apps without modifying the core codebase.

---

## Download & Install

**Packaged releases** are published on the repository's
[**Releases**](../../releases) page (built and attached automatically when a
`v*` tag is pushed — see [`.github/workflows/release.yml`](.github/workflows/release.yml)).

Each release has one package per desktop platform:

| Desktop | Asset | Install |
|---|---|---|
| **Windows 10/11** (x64) | `caribou-hub-<version>-windows.zip` | Extract, then in PowerShell: `pnpm install --prod` and `pnpm app:install` (Start Menu + Desktop shortcuts, windowless `CaribouHub.exe`) |
| **Linux** (x64) | `caribou-hub-<version>-linux.tar.gz` | `tar xzf …`, then `pnpm install --prod` and `pnpm app:install` (app-launcher entry) |

```bash
# Linux example
tar xzf caribou-hub-<version>-linux.tar.gz && cd caribou-hub-<version>-linux
pnpm install --prod     # compiles the native SQLite driver for this machine
pnpm app:install        # clickable "Caribou Hub" launcher
pnpm app                # or: start the server and open it in your browser
```

A release package is the prebuilt app (`dist/`), the DB migrations, the
launcher scripts for that platform and the drone-side stacks the Hub serves
(`companion_scripts/`) — no cloud account, no database server. First run
creates `./data` (embedded SQLite + file storage) and serves on
http://localhost:3000. Each package is smoke-tested in CI on its own OS
(extract → `pnpm install --prod` → launch → probe → stop) before publishing.
Prerequisites: **Node.js 22+** and **pnpm**. To build locally:
`pnpm package:linux` / `pnpm package:windows`, then `node scripts/smoke-release.mjs`.

For development from source, see [Getting Started](#getting-started).

---

## Architecture

The system consists of three tiers: the browser-based frontend, the Node.js server, and one or more companion computers (typically Raspberry Pi units mounted on drones). The browser communicates with the server via tRPC over HTTP for CRUD operations and Socket.IO over WebSocket for real-time data.

The drone data plane runs in one of two per-drone modes (the Hub re-broadcasts either to browsers over Socket.IO identically):

- **Push** (default, benchtop/LAN): companion computers `POST` sensor data to REST endpoints, poll a job queue for reverse commands, and hold a Socket.IO connection for streaming.
- **Pull** (Tailscale fleets over 4G): each drone runs a small WebSocket service and the Hub opens an **outbound** connection to it, pulling telemetry and — when it holds the single-writer **control lease** — sending commands. See [docs/architecture/Caribou_Drone_Stream_Protocol.md](docs/architecture/Caribou_Drone_Stream_Protocol.md).

```
┌──────────────────────────────────────────────────────────────────────┐
│                         Caribou Hub Web UI                            │
│  ┌───────────┐  ┌──────────────────────────────────────────────────┐ │
│  │  Sidebar   │  │  Active App Window                              │ │
│  │  (AppBar)  │  │   LidarApp · TelemetryApp · CameraFeedApp      │ │
│  │            │  │   FlightAnalyticsApp · LogsOtaApp               │ │
│  │  [+] Store │  │   DroneConfig · AppRenderer (custom apps)       │ │
│  └───────────┘  └──────────────────────────────────────────────────┘ │
└─────────────────────────────┬────────────────────────────────────────┘
                              │  tRPC (HTTP)  +  Socket.IO (WS)
┌─────────────────────────────┴────────────────────────────────────────┐
│                        Express Server                                │
│  ┌───────────┐  ┌───────────┐  ┌───────────┐  ┌─────────────────┐   │
│  │  tRPC     │  │  REST API │  │  WebSocket│  │ Parser Executor │   │
│  │  Router   │  │  /api/rest│  │  Server   │  │ (Python sandbox)│   │
│  └───────────┘  └───────────┘  └───────────┘  └─────────────────┘   │
│                         │                                            │
│  ┌──────────────────────┴───────────────────────────────────────┐    │
│  │  Drizzle ORM → SQLite (local)      Local File Storage        │    │
│  └──────────────────────────────────────────────────────────────┘    │
└─────────────────────────────▲────────────────────────────────────────┘
                              │  REST + Socket.IO
┌─────────────────────────────┴────────────────────────────────────────┐
│                Companion Computer (Raspberry Pi)                     │
│                                                                      │
│  telemetry_forwarder.py → POST /api/rest/telemetry/ingest            │
│  raspberry_pi_client.py → tRPC droneJobs.getPendingJobs (polling)    │
│  camera_stream_service.py → POST /api/rest/camera/stream-register    │
│  logs_ota_service.py → REST + Socket.IO (logs, OTA, diagnostics)     │
│    ├─ FCLogSyncer: HTTP GET from FC net_webserver (primary)          │
│    ├─ Multipart upload to the Hub's local storage (preferred, base64 fallback)        │
│    └─ MAVFTP fallback if FC webserver unreachable                    │
└──────────────────────────────┬───────────────────────────────────────┘
                               │  HTTP (port 8080)
┌──────────────────────────────┴───────────────────────────────────────┐
│              Flight Controller (ArduPilot + net_webserver.lua)        │
│                                                                      │
│  net_webserver.lua — Lua scripting applet (AP_Scripting)             │
│    Serves SD card files over HTTP on port 8080 (WEB_BIND_PORT)       │
│    /mnt/APM/LOGS/ → HTML directory listing of .BIN log files         │
│    /mnt/APM/LOGS/00000042.BIN → direct file download                 │
│    / → status page (firmware, uptime, arm state, GPS)                │
│  Also accessible via MAVLink/MAVFTP (serial or TCP, used as fallback)│
└──────────────────────────────────────────────────────────────────────┘
```

### Technology Stack

| Layer | Technology |
|---|---|
| Frontend | React 19, TypeScript, Tailwind CSS 4, shadcn/ui, Recharts, Three.js, Leaflet, Socket.IO client |
| Backend | Express 4, tRPC 11, Socket.IO server, Drizzle ORM |
| Database | SQLite (embedded local file via better-sqlite3) |
| File Storage | Local filesystem (`./data/storage`, served at `/files/*`) |
| Authentication | Single local operator (no login); per-drone API keys (companion computers) |
| Parser Runtime | Python 3.11 subprocess sandbox (custom app parsers) |
| Companion Scripts | Python 3.11 with MAVSDK, aiohttp, python-socketio, psutil |
| FC Web Server | ArduPilot [net_webserver.lua](https://github.com/ArduPilot/ardupilot/blob/master/libraries/AP_Scripting/applets/net_webserver.lua) (Lua scripting applet, port 8080) |

### Key Directories

```
client/
  src/
    components/
      AppSidebar.tsx              ← Sidebar navigation with app icons
      apps/
        LidarApp.tsx              ← RPLidar point cloud visualization
        TelemetryApp.tsx          ← Flight telemetry dashboard
        CameraFeedApp.tsx         ← Gimbal camera control & status
        FlightAnalyticsApp.tsx    ← Post-flight log analysis
        LogsOtaApp.tsx            ← FC logs, OTA firmware, diagnostics, remote logs
        AppStore.tsx              ← App marketplace
        AppBuilder.tsx            ← 4-step app creation wizard
        AppRenderer.tsx           ← Runtime renderer for custom apps
        UIBuilder.tsx             ← Drag-and-drop widget layout editor
      widgets/
        PointCloudCanvas.tsx      ← Three.js 3D point cloud renderer
        PointCloudCanvas2D.tsx    ← HTML5 Canvas 2D polar renderer
        LineChartWidget.tsx       ← Rolling time-series chart
        BarChartWidget.tsx        ← Bar chart widget
    pages/
      Home.tsx                    ← Hub layout and app routing
      DroneConfig.tsx             ← Drone management panel
      AppManagement.tsx           ← Custom app administration
    hooks/
      useDroneSelection.ts       ← Per-app drone selection with persistence
    lib/
      flight-charts.ts           ← DataFlash parser and chart definitions
server/
  routers.ts                     ← tRPC procedures (auth, drones, apps, logs, OTA, diagnostics)
  rest-api.ts                    ← REST endpoints for companion computers
  websocket.ts                   ← Socket.IO event handling and broadcast functions
  parserExecutor.ts              ← Python sandbox for custom app parsers
  db.ts                          ← Core database query helpers
  logsOtaDb.ts                   ← Database helpers for FC logs, firmware, diagnostics
  droneJobsDb.ts                 ← Database helpers for drone job queue
  storage.ts                     ← Local filesystem storage helpers
drizzle/
  schema.ts                      ← Database schema (15 tables)
companion_scripts/
  telemetry_forwarder.py         ← MAVLink + UAVCAN telemetry relay
  raspberry_pi_client.py         ← Job queue poller and file delivery client
  camera_stream_service.py       ← go2rtc + Tailscale WebRTC stream manager
  logs_ota_service.py            ← FC log download, OTA firmware, diagnostics, remote logs
  *.service                      ← Systemd unit files for each companion script
  install_*.sh                   ← Interactive install scripts for Pi deployment
docs/
  LOGS_OTA_PIPELINE.md           ← Logs & OTA pipeline architecture
  PARSER_OUTPUT_FORMAT.md        ← Custom parser output specification
  UI_SCHEMA_SPEC.md              ← UI Builder schema specification
  CARIBOU_DEPLOYMENT_TEMPLATE.md  ← Edge deployment template for custom parsers
  architecture/                  ← System architecture documents
  sdk/                           ← SDK documentation (5 levels)
  reference/                     ← Flight-Log-Analyser reference, legacy SIYI SDK docs
  archive/                       ← Historical test findings and debug notes
shared/
  types.ts                       ← Shared TypeScript types
```

---

## Applications

### RPLidar Terrain Mapping (Core)

Real-time 2D LiDAR point cloud visualization from an RPLidar sensor. Supports both a 2D polar canvas view with distance-based color gradient and a 3D WebGL view with orbit controls and elevation mapping. Includes a demo mode for testing without hardware.

### Flight Telemetry

Real-time flight controller dashboard displaying attitude (roll, pitch, yaw), position (lat, lon, altitude), GPS status, battery voltage (FC and UAVCAN), and flight status. Data arrives via the `telemetry_forwarder.py` companion script, which reads MAVLink telemetry via MAVSDK and optionally monitors UAVCAN battery data via DroneCAN.

### Camera Feed (Multi-Stream)

A generic, multi-stream camera application where users can add as many camera sources as they want. Each stream connects to a go2rtc instance running on a companion computer, with video delivered via WebRTC through Tailscale Funnel for sub-second latency. The Hub acts as a WHEP SDP relay — only signaling passes through the server; media flows peer-to-peer. Users can add streams from registered drones (auto-discovered via companion heartbeat) or by entering a manual WHEP URL. The interface provides a responsive grid layout (1/2/3 columns), drag-and-drop reorder, per-stream fullscreen toggle, connection quality bars, and localStorage persistence of stream configurations.

### Flight Analytics

Post-flight log analysis with a full ArduPilot DataFlash binary parser running in the browser. Parses `.BIN` and `.log` files into 18 chart types across 6 categories (Attitude, Navigation, Power, Vibration, Radio, EKF). Features include a color-coded flight mode timeline, GPS track map with altitude gradient, mode-based filtering (click a mode segment to zoom all charts), brush-select zoom (click-and-drag on any chart), flight summary with Markdown export, side-by-side log comparison, and instant restore across app switches via module-level cache.

### Logs & OTA Updates

Four-tab interface for remote flight controller management and companion computer monitoring, powered by the `logs_ota_service.py` companion script:

**FC Logs** — Scan the flight controller's SD card for `.BIN` and `.log` files. The primary data path uses HTTP via the ArduPilot [`net_webserver.lua`](https://github.com/ArduPilot/ardupilot/blob/master/libraries/AP_Scripting/applets/net_webserver.lua) applet running on the FC (port 8080): the `FCLogSyncer` class in `logs_ota_service.py` parses the HTML directory listing at `/mnt/APM/LOGS/`, downloads files to a local cache on the Pi, and uploads them to the Hub's local storage. MAVFTP is retained as a fallback when the FC web server is unreachable. Completed logs can be saved directly to the user's PC via a server-side download proxy (`GET /api/rest/logs/fc-download/:logId`) that streams from local storage with `Content-Disposition: attachment`. For logs still on the FC, the download button dispatches the companion job and auto-triggers the browser download once the upload completes. Completed logs can also be sent directly to the Flight Analytics app for parsing (checks if the app is installed first). The companion script supports both multipart file upload (preferred, no base64 overhead) and base64 JSON upload (backward-compatible fallback). Real-time download progress via WebSocket.

**OTA Updates** — Upload firmware files (`.abin`/`.apj`, max 50 MB) and flash them to the flight controller via MAVFTP. Monitors the ArduPilot firmware rename sequence (`ardupilot.abin` → `ardupilot-verify.abin` → `ardupilot-flash.abin` → `ardupilot-flashed.abin`) with real-time progress. Includes a safety warning dialog before flashing.

**Diagnostics** — Live system health gauges (CPU, memory, disk, temperature) with color-coded thresholds, systemd service status grid (active/inactive/failed), and network interface table (IP, RX/TX bytes). Data collected every 10 seconds via `psutil` on the companion computer.

**Remote Logs** — Real-time terminal view of `journalctl` output from any companion service (telemetry-forwarder, logs-ota, camera-stream, caribou-hub-client). Start/stop streaming with service selector dropdown. Lines arrive via Socket.IO in buffered batches.

### Drone Configuration

Administration panel for managing drones and connectivity. Register drones, generate and manage API keys, run multi-endpoint connection tests with latency reporting, upload files for drone delivery, view job history, and generate ready-to-use Python relay configuration snippets.

### Mission Planner

Plan, fence, rally and fly ArduPilot missions from the Hub (Leaflet/OpenStreetMap):

- **Plan** — waypoints, inclusion/exclusion fences and rally points on the map; survey, perimeter, orbit and spiral patterns; templates; undo/redo; QGroundControl `.plan` and ArduPilot `.waypoints` import/export; validation against the fences and limits.
- **Fly** — Upload, Arm, Start, Pause and RTL, executed on the drone by the optional `mission-planner` service (`companion_scripts/install_mission_planner.sh`, see [Companion Computer Setup](#companion-computer-setup)).
- **Safety** — mission status changes only when the drone confirms; uploads are verified by reading the mission back; Arm and Start run only if the FC holds the exact plan on screen, expire after 15 s and are never retried; Start is refused unless the vehicle is armed; Pause and RTL jump the queue and RTL cancels queued Arm/Start/Upload.
- **Status** — tested against a simulated FC only; it needs a bench test on a real Caribou before field use. Requires ArduCopter `AUTO_OPTIONS` to include 2 and a dedicated MAVLink link for the service.

---

## App Store & App Builder

The **App Store** provides a discovery and installation interface for built-in and custom apps. Per-user installation state is tracked in the database.

The **App Builder** is a four-step wizard for creating custom data pipeline apps:

1. **Data Source** — Choose `custom_endpoint` (gets its own REST ingest URL), `stream_subscription` (subscribe to existing streams), or `passthrough` (direct WebSocket relay).
2. **Parser Upload** — Write a Python `parse_payload()` function with a `SCHEMA` dictionary defining output fields. The parser runs in a sandboxed Python 3.11 subprocess. A test runner validates it before proceeding.
3. **UI Builder** — Drag-and-drop widget layout editor. Widget types: Text, Gauge, Line Chart, Bar Chart, LED Indicator, Map, Video, Canvas (2D/3D point cloud). Each widget binds to a schema field.
4. **Publish** — Save with versioning and make available in the App Store.

The **App Renderer** instantiates custom apps at runtime, connecting widgets to live data via Socket.IO or REST polling. The **App Management** page provides editing, deletion, version history, and rollback.

---

## Companion Computer Integration

### Services Overview

Five companion scripts run on the Raspberry Pi, each as a systemd service with automatic restart and journald logging:

| Service | Script | systemd Unit | Purpose |
|---|---|---|---|
| Telemetry Forwarder | `telemetry_forwarder.py` | `telemetry-forwarder.service` | MAVLink + UAVCAN telemetry relay to Hub |
| Hub Client | `raspberry_pi_client.py` | `caribou-hub-client.service` | Job queue polling and file delivery |
| Camera Stream | `camera_stream_service.py` | `camera-stream.service` | go2rtc + Tailscale WebRTC stream management |
| Logs & OTA | `logs_ota_service.py` | `logs-ota.service` | FC log download, OTA flash, diagnostics, remote logs |

Each service has a corresponding install script (`install_*.sh`) that handles dependency installation, environment configuration, script deployment, and systemd service setup.

### Data Ingestion (Pi → Hub)

Python companion scripts POST sensor data to REST endpoints, authenticated with `api_key` and `drone_id`.

| Endpoint | Method | Payload | Source Script |
|---|---|---|---|
| `/api/rest/pointcloud/ingest` | POST | Polar scan points and statistics | External LiDAR relay |
| `/api/rest/telemetry/ingest` | POST | MAVLink attitude, position, GPS, battery | `telemetry_forwarder.py` |
| `/api/rest/camera/stream-register` | POST | WHEP URL registration (companion heartbeat) | `camera_stream_service.py` |
| `/api/rest/camera/stream-unregister` | POST | WHEP URL deregistration (graceful shutdown) | `camera_stream_service.py` |
| `/api/rest/flightlog/upload` | POST | Base64-encoded `.BIN` files | `telemetry_forwarder.py` |
| `/api/rest/logs/fc-list` | POST | Discovered FC log files from SD card | `logs_ota_service.py` |
| `/api/rest/logs/fc-progress` | POST | FC log download progress updates | `logs_ota_service.py` |
| `/api/rest/logs/fc-upload` | POST | Downloaded FC log content (base64) | `logs_ota_service.py` |
| `/api/rest/firmware/progress` | POST | Firmware flash progress and stage | `logs_ota_service.py` |
| `/api/rest/diagnostics/report` | POST | System health snapshot (CPU, mem, disk, temp, services) | `logs_ota_service.py` |
| `/api/rest/payload/:appId/ingest` | POST | Custom app JSON payloads | Custom relay scripts |

### Job Execution (Hub → Pi)

A polling-based job queue pushes tasks to the companion computer. Jobs follow a `pending → in_progress → completed/failed` lifecycle.

| Job Type | Description | Handler |
|---|---|---|
| `upload_file` | Download a file from local storage to a target path on the Pi | `raspberry_pi_client.py` |
| `update_config` | Update configuration files | `raspberry_pi_client.py` |
| `restart_service` | Restart a systemd service | `raspberry_pi_client.py` |
| `upload_mission` | Write mission + fence + rally to the FC, verify by read-back | `mission_planner.py` |
| `arm_vehicle` / `start_mission` | Arm; start AUTO only if armed and holding the expected plan (expire in 15 s, never retried) | `mission_planner.py` |
| `pause_mission` / `rtl` | Hold / return to launch (priority; RTL cancels queued flight actions) | `mission_planner.py` |
| `scan_fc_logs` | List FC log files — reads from local cache (instant) or on-demand HTTP listing from FC `net_webserver.lua`, MAVFTP fallback | `logs_ota_service.py` |
| `download_fc_log` | Download FC log — serves from local cache, or on-demand HTTP download from FC `net_webserver.lua`, MAVFTP fallback; uploads to the Hub's local storage via multipart (preferred) or base64 | `logs_ota_service.py` |
| `flash_firmware` | Flash firmware to FC via MAVFTP with stage monitoring | `logs_ota_service.py` |

### Relay Configuration

The Drone Configuration page generates Python snippets. Example environment:

```bash
WEB_SERVER_URL=http://<hub-ip>:3000/api/rest
API_KEY=your_api_key
DRONE_ID=caribou_001
```

---

## REST API Reference

All ingest endpoints require `api_key` and `drone_id` in the request body.

| Endpoint | Method | Purpose |
|---|---|---|
| `/api/rest/health` | GET | Health check |
| `/api/rest/test-connection` | POST | Validate API key and drone ID |
| `/api/rest/pointcloud/ingest` | POST | Receive LiDAR scan data |
| `/api/rest/pointcloud/latest/:droneId` | GET | Polling fallback for latest scan |
| `/api/rest/telemetry/ingest` | POST | Receive flight telemetry |
| `/api/rest/camera/stream-register` | POST | Register WHEP URL (companion heartbeat) |
| `/api/rest/camera/stream-unregister` | POST | Unregister WebRTC stream URL |
| `/api/rest/camera/stream-status/:droneId` | GET | Get current stream URL |
| `/api/rest/camera/whep-proxy/:droneId` | POST | WHEP SDP proxy — relays WebRTC signaling to go2rtc on companion |
| `/api/rest/flightlog/upload` | POST | Upload flight log from Pi |
| `/api/rest/logs/fc-list` | POST | Report discovered FC log files |
| `/api/rest/logs/fc-progress` | POST | Update FC log download progress |
| `/api/rest/logs/fc-upload` | POST | Upload downloaded FC log to local storage (base64) |
| `/api/rest/logs/fc-upload-multipart` | POST | Upload downloaded FC log to local storage (multipart, preferred) |
| `/api/rest/logs/fc-download/:logId` | GET | Download proxy — streams FC log from local storage to browser (session auth) |
| `/api/rest/firmware/progress` | POST | Update firmware flash progress |
| `/api/rest/diagnostics/report` | POST | Submit system diagnostics snapshot |
| `/api/rest/payload/:appId/ingest` | POST | Receive custom app payload |

### Point Cloud Ingest Example

```json
{
  "api_key": "string",
  "drone_id": "string",
  "timestamp": "ISO8601",
  "points": [
    { "angle": 0.0, "distance": 1000.0, "quality": 63, "x": 1000.0, "y": 0.0 }
  ],
  "stats": {
    "point_count": 800,
    "valid_points": 750,
    "min_distance": 100.0,
    "max_distance": 8000.0,
    "avg_distance": 2500.0,
    "avg_quality": 45.0
  }
}
```

---

## WebSocket Events

Socket.IO handles all real-time data distribution using room-based routing.

| Event | Direction | Description |
|---|---|---|
| `subscribe` / `unsubscribe` | Client → Server | Join or leave a drone's data room |
| `subscribe_camera` / `unsubscribe_camera` | Client → Server | Join or leave camera status room |
| `subscribe_app` / `unsubscribe_app` | Client → Server | Join or leave custom app room |
| `subscribe_logs` / `unsubscribe_logs` | Client → Server | Join or leave logs room for a drone |
| `subscribe_stream` / `unsubscribe_stream` | Client → Server | Join or leave a data stream room |
| `register_companion` | Client → Server | Companion computer self-registration |
| `camera_command` | Client → Server | Forward camera command to companion |
| `log_stream_request` | Client → Server → Pi | Start/stop remote journalctl stream |
| `pointcloud` | Server → Client | LiDAR scan data |
| `telemetry` | Server → Client | Flight telemetry data |
| `camera_status` | Server → Client | Camera status |
| `camera_response` | Server → Client | Camera command response |
| `camera_stream` | Server → Client | WebRTC stream URL update |
| `app_data` | Server → Client | Custom app parsed data |
| `fc_log_progress` | Server → Client | FC log download progress |
| `firmware_progress` | Server → Client | Firmware flash progress and stage |
| `diagnostics` | Server → Client | Live system diagnostics snapshot |
| `log_stream` | Server → Client | Buffered journalctl lines |
| `log_stream_line` | Pi → Server | Raw journalctl lines from companion |

---

## tRPC Routers

| Router | Key Procedures | Purpose |
|---|---|---|
| `auth` | `me`, `logout` | Authentication state and session management |
| `pointcloud` | `getLatest`, `getHistory` | Point cloud data queries |
| `telemetry` | `getLatest`, `getHistory` | Telemetry data queries |
| `appBuilder` | `create`, `update`, `list`, `get`, `delete`, `testParser` | Custom app CRUD and parser testing |
| `drones` | `list`, `register`, `update`, `delete`, `generateApiKey` | Drone fleet management |
| `droneJobs` | `create`, `list`, `getPendingJobs`, `acknowledge`, `complete` | Job queue operations |
| `flightLogs` | `list`, `get`, `upload`, `delete` | Flight log management |
| `fcLogs` | `list`, `get`, `requestScan`, `requestDownload`, `sendToAnalytics`, `delete` | FC log scanning, download, download-to-PC, and cross-app transfer |
| `firmware` | `list`, `get`, `upload`, `requestFlash` | Firmware upload and flash management |
| `diagnostics` | `latest`, `history` | System diagnostics queries |
| `missions` | `list`, `get`, `create`, `save`, `duplicate`, `delete`, `templates`, `upload`, `arm`, `start`, `pause`, `rtl`, `jobs` | Mission Planner plans and flight actions |
| `system` | `health`, `hubAddresses` | Hub health; how a drone can reach this Hub (tailnet first) |

---

## Database Schema

Twenty tables organized across six domains.

| Table | Purpose |
|---|---|
| **Auth & Users** | |
| `users` | Local operator account (openId, name, email, role) |
| **Drone Fleet** | |
| `drones` | Registered drone inventory (droneId, name, lastSeen) |
| `apiKeys` | Per-drone authentication keys |
| `droneJobs` | Hub-to-Pi job queue (type, payload, status, timestamps) |
| `droneFiles` | Uploaded files for drone delivery |
| **Sensor Data** | |
| `scans` | Point cloud scan metadata |
| `telemetry` | Flight telemetry snapshots (JSON) |
| **Flight Logs & OTA** | |
| `flightLogs` | Uploaded flight log metadata and local storage references |
| `fcLogs` | FC SD card log files (discovered, downloading, completed) |
| `firmwareUpdates` | Firmware uploads and flash status tracking |
| `systemDiagnostics` | Periodic companion computer health snapshots |
| **Custom Apps** | |
| `customApps` | App Builder definitions (parser, schema, UI) |
| `userApps` | Per-user app installations |
| `appVersions` | App version history for rollback |
| `appData` | Parsed payload storage for custom apps |
| **Mission Planner** | |
| `missions` | Plans per drone (settings, revision guard, uploaded plan hash, status) |
| `missionWaypoints` / `missionFences` / `missionRallyPoints` | Plan items (cascade with the mission) |
| `missionTemplates` | Reusable waypoint templates |

---

## Getting Started

### Prerequisites

- Node.js 22+
- pnpm package manager
- Python 3.11+ (only for the custom-app parser sandbox; optional otherwise).
  On Windows the Hub finds it via the `py -3` launcher or `python` on PATH
  (Microsoft Store stubs are skipped); `CARIBOU_PYTHON` overrides the search.

No database server or cloud account is required — the Hub uses an embedded
SQLite database and local file storage, both created automatically on first run.

### Run locally (development)

```bash
pnpm install
pnpm dev
```

Then open <http://localhost:3000>. On first launch the Hub creates
`./data/caribou.db` (schema auto-migrated) and `./data/storage/` for uploaded
files. There is no login — the local operator is treated as the admin.

### Build & run (production)

```bash
pnpm build
pnpm start
```

This bundles the client and server into `dist/` and serves the built assets
from the same Express process.

### Run as a desktop app (one click)

To launch the Hub like a desktop application — one click boots the local server
and opens it in your browser — install the desktop launcher:

```bash
pnpm app:install     # builds once, then adds "Caribou Hub" to your app launcher
```

Now open your app launcher/search, type **Caribou Hub**, and click it: the server
starts (detached, production mode on port 3000) and your browser opens to it. A
matching **Caribou Hub (Stop)** entry shuts it down. Clicking the launcher again
while it's running just re-opens the browser (it won't start a second copy).

Equivalent commands (any platform — macOS/Windows have no `.desktop`, use these):

```bash
pnpm app        # build-if-needed, start the server, open the browser
pnpm app:stop   # stop the running instance
```

On **Windows**, `pnpm app:install` adds **Caribou Hub** to the Start Menu and
Desktop. The shortcut runs `CaribouHub.exe`, a windowless launcher compiled
locally with the in-box .NET Framework compiler (no download, no SmartScreen
prompt); `pnpm app:exe` rebuilds it and `scripts\caribou-hub.cmd` is the
fallback. Allow Node through Windows Firewall on **Private networks** so the
drone can reach the Hub.

Behavior/notes:

- Uses a Chromium/Chrome/Edge **app window** if one is installed (looks native),
  otherwise opens your default browser.
- One checkout is one Hub: a click never starts a second server over the same
  `./data`; it opens the running one. A click after `git pull` rebuilds first
  (`CARIBOU_NO_BUILD=1` opts out).
- Port via `CARIBOU_PORT` (default `3000`); set `CARIBOU_NO_BROWSER=1` to start
  headless. Logs go to `data/hub.log`, pid to `data/hub.pid`.
- This runs the **production** build and shares `./data` with it. Don't run it at
  the same time as `pnpm dev` against the same data directory (two instances would
  both write the DB and both pull the same drones).

### Environment Variables

All configuration is optional — see [`.env.example`](.env.example). Copy it to
`.env` only to override a default:

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `3000` | Port the Hub listens on (auto-bumps if busy) |
| `DATABASE_URL` | `./data/caribou.db` | SQLite file path (or `file:`/`sqlite:` URL) |
| `STORAGE_DIR` | `./data/storage` | Directory for uploaded files |
| `PUBLIC_BASE_URL` | drone-facing address | Absolute base URL drones use to fetch files; when unset the Hub uses the request host unless it is localhost, else its own tailnet address |
| `HOST` | `0.0.0.0` | Bind address (`127.0.0.1` restricts the Hub to this machine) |
| `CARIBOU_PYTHON` | auto | Python 3 interpreter for the parser sandbox |

### Accessing the Hub from other devices

`pnpm dev`/`pnpm start` listen on all interfaces, so the Hub is reachable on the
LAN at `http://<hub-ip>:3000`. The Hub works out how a drone can reach it
(tailnet MagicDNS name first, then LAN; never `localhost`) and uses that for
firmware/file job URLs and for every address shown in **Drone Configuration**
(Hub Base URL, endpoint list, `.env` snippet), where the candidates are offered
as one-click choices with an override. Set `PUBLIC_BASE_URL` to pin it.

**Remote access (drones in the field, over 4G).** Drones and Hubs are never on
the same network in production, so Caribou uses a **Tailscale mesh**: every Hub
and drone joins one tailnet, the Hub is served over HTTPS via `tailscale serve`,
and access is scoped per fleet/operator with ACL tags. See
[docs/architecture/Tailscale_Network_Architecture.md](docs/architecture/Tailscale_Network_Architecture.md)
for the design and [infra/tailscale/](infra/tailscale/) for the ACL policy and
setup scripts.

### Companion Computer Setup

Caribou drones are provisioned by the
[Caribou System Unit](https://github.com/Pan-Robotics/Caribou-System-Unit)
(`Installation/bootstrap_drone.sh`: Tailscale join, `csu.service` with HubLink
on `:8765`, CAN). Then, in Drone Configuration, set the drone's Data Plane to
**Pull** with its MagicDNS name. A drone can also register that itself with
`POST /api/rest/drone/connection` (its own API key).

Optional drone-side stacks run in parallel to `csu.service`; each needs its own
MAVLink endpoint from the Pixhawk (`csu` `:14540`, `logs-ota` `:14550`,
`mission-planner` `:14560`):

```bash
# Mission Planner (Upload/Arm/Start/Pause/RTL); own venv with mavsdk==3.17.4,
# inherits DRONE_ID/API_KEY from ~/caribou-csu.env, writes ~/caribou-mission.env
sudo ./install_mission_planner.sh
```

The Hub serves its current copies of these files read-only over the tailnet:
`GET /companion/manifest.json` (SHA-256 per file) and
`GET /companion/files/<name>` (always LF). There is deliberately no
`/companion/install.sh` on Caribou.

The legacy per-service installers (Raspberry Pi companion) remain:

```bash
# Hub client (job queue poller)
sudo ./install_hub_client.sh

# Telemetry forwarder (MAVLink + UAVCAN relay)
sudo ./install_telemetry_forwarder.sh

# Camera services (go2rtc + Tailscale + stream registration)
sudo ./install_camera_services.sh

# Logs & OTA (FC logs, firmware flash, diagnostics, remote logs)
sudo ./install_logs_ota.sh
```

Each installer prompts for the Hub URL, drone ID, API key, and service-specific configuration (serial port, UDP address, etc.).

---

## Feature Status

| Feature | Status |
|---|---|
| RPLidar Terrain Mapping | **Implemented** |
| Flight Telemetry | **Implemented** |
| Camera Feed (Multi-Stream) | **Implemented** |
| Flight Analytics (18 charts, GPS map, brush zoom, compare) | **Implemented** |
| Drone Configuration & API Keys | **Implemented** |
| Logs & OTA Updates (FC logs, firmware flash, diagnostics, remote logs) | **Implemented** |
| App Store & Installation | **Implemented** |
| App Builder (parser + UI wizard) | **Implemented** |
| App Renderer (runtime widget engine) | **Implemented** |
| App Management & Versioning | **Implemented** |
| REST API (Pi integration) | **Implemented** |
| Drone Job Queue (Hub → Pi) | **Implemented** |
| Remote access over Tailscale (push + pull data plane) | **Implemented** |
| Single-writer control lease + per-payload command manifest | **Implemented** |
| One-click desktop launcher + packaged releases (Windows + Linux) | **Implemented** |
| Mission Planner (plan, fence, rally, fly) | **Implemented** — simulated-FC tested; bench test on a real Caribou pending |

---

## License

MIT License

## Acknowledgments

- **RPLidar C1** by SLAMTEC
- **ArduPilot** DataFlash log format, MAVFTP protocol, and [`net_webserver.lua`](https://github.com/ArduPilot/ardupilot/blob/master/libraries/AP_Scripting/applets/net_webserver.lua) HTTP file server
- **MAVSDK** for flight controller communication
- **shadcn/ui** for UI components
- **tRPC** for type-safe APIs
