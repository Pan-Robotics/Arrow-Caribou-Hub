# Caribou Hub — Architecture & Feature Reference

**Version:** April 2026  
**Author:** Pan Robotics  
**Status:** Core platform, Logs & OTA pipeline and Mission Planner implemented (Mission Planner simulated-FC tested; real-aircraft bench test pending)

---

## 1. Overview

Caribou Hub is a modular, web-based ground station for managing unmanned aerial vehicle (UAV) data pipelines. It aggregates real-time sensor streams, post-flight analytics, drone configuration, and a developer-extensible app framework into a single-page application. The platform is designed around a **hub-and-spoke model**: a persistent sidebar provides instant access to any installed application, while a pluggable App Builder allows third-party developers to create new data pipeline apps without modifying the core codebase.

The system connects to one or more companion computers (typically Raspberry Pi units mounted on drones) that run Python companion scripts. These scripts push sensor data — LiDAR point clouds, MAVLink/UAVCAN telemetry, camera streams, flight controller logs, system diagnostics, and arbitrary payloads — to Caribou Hub's REST endpoints. The server validates, stores, and broadcasts the data in real time over WebSocket to all connected browser clients. A polling-based job queue enables the reverse direction: the web UI can push files, configuration updates, and commands back to the companion computer.

### Technology Stack

| Layer | Technology |
|---|---|
| Frontend | React 19, TypeScript, Tailwind CSS 4, shadcn/ui, Recharts, Three.js, Leaflet, Socket.IO client |
| Backend | Express 4, tRPC 11, Socket.IO server, Drizzle ORM |
| Database | SQLite (embedded local file via better-sqlite3) |
| File Storage | Local filesystem (`./data/storage`, served at `/files/*`) for flight logs, drone files, media |
| Authentication | Single local operator (no login); per-drone API keys (companion computers) |
| Parser Runtime | Python 3.11 subprocess sandbox (custom app payload parsing) |
| FC Web Server | ArduPilot [net_webserver.lua](https://github.com/ArduPilot/ardupilot/blob/master/libraries/AP_Scripting/applets/net_webserver.lua) (Lua scripting applet, port 8080) |

---

## 2. System Architecture

The architecture consists of three tiers: the browser-based frontend, the Node.js server, and the companion computer fleet. Communication between the browser and server uses tRPC over HTTP for CRUD operations and Socket.IO over WebSocket for real-time data streams. Communication between companion computers and the server uses authenticated REST endpoints for data ingestion and a tRPC-based job queue for reverse command delivery.

```
┌──────────────────────────────────────────────────────────────────────┐
│                         Caribou Hub Web UI                            │
│  ┌───────────┐  ┌──────────────────────────────────────────────────┐ │
│  │  Sidebar   │  │  Active App Window                              │ │
│  │  (AppBar)  │  │   LidarApp · TelemetryApp · CameraFeedApp      │ │
│  │            │  │   FlightAnalyticsApp · LogsOtaApp · DroneConfig │ │
│  │  [+] Store │  │   AppRenderer (custom apps)                     │ │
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
│  │  Drizzle ORM → SQLite (local)    Local File Storage        │    │
│  └──────────────────────────────────────────────────────────────┘    │
└─────────────────────────────▲────────────────────────────────────────┘
                              │  REST + WebSocket
┌─────────────────────────────┴────────────────────────────────────────┐
│                Companion Computer (Raspberry Pi)                     │
│  raspberry_pi_client.py → Job polling + file upload/config          │
│  telemetry_forwarder.py → POST /api/rest/telemetry/ingest           │
│  logs_ota_service.py → FC logs, OTA firmware, diagnostics, log stream│
│  camera_stream_service.py → go2rtc management + stream registration │
└──────────────────────────────────────────────────────────────────────┘
```

### Data Flow Summary

The six primary data flows are as follows. First, **FC-to-companion log sync**: the `FCLogSyncer` class in `logs_ota_service.py` downloads flight log files from the ArduPilot [`net_webserver.lua`](https://github.com/ArduPilot/ardupilot/blob/master/libraries/AP_Scripting/applets/net_webserver.lua) applet running on the flight controller (HTTP on port 8080), caching them locally on the Pi for instant access; MAVFTP over MAVLink is used as a fallback when the web server is unreachable. Second, **companion-to-hub ingestion**: Python relay scripts on the Pi POST sensor data to REST endpoints, authenticated via per-drone API keys. This covers LiDAR point clouds, MAVLink/UAVCAN telemetry, camera status, FC log files, firmware flash progress, and system diagnostics. Third, **hub-to-browser broadcast**: the server validates incoming data, stores metadata in the local SQLite database, and broadcasts payloads over Socket.IO to all subscribed browser clients. Fourth, **browser-to-hub operations**: the React frontend calls tRPC procedures for CRUD operations (drone management, log uploads, app configuration) and receives real-time data via Socket.IO subscriptions. Fifth, **hub-to-companion commands**: the drone jobs system enables reverse communication — the web UI creates jobs (file uploads, config changes, FC log scans, FC log downloads, firmware flashes), and the Pi polls for pending jobs and executes them. Sixth, **bidirectional log streaming**: the browser requests journalctl output from a specific companion service via Socket.IO; the Hub relays the request to the companion, which spawns a `journalctl -f` subprocess and streams lines back through the Hub to the browser in real-time.

---

## 3. Windows & Applications

### 3.1 Application Sidebar

The left-hand sidebar is the primary navigation mechanism. At the top sits the **Caribou Hub arrow logomark**. Below it, the sidebar displays **core apps** (always visible, cannot be uninstalled), followed by **installed apps** (built-in or custom apps the user has added from the App Store). At the bottom, **pinned utility apps** (Drone Configuration) appear above the **[+] button**, which opens the App Store to discover and install new apps.

Switching between apps is instantaneous. Each app's state persists through one of several mechanisms: a module-level JavaScript cache (for Flight Analytics), Socket.IO reconnection (for real-time streaming apps), or localStorage (for drone selection and UI preferences). No re-download or re-parse occurs when returning to a previously viewed app within the same browser session.

### 3.2 RPLidar Terrain Mapping (Core App)

The flagship application displays real-time 2D LiDAR point cloud data from an RPLidar sensor mounted on the drone. Data arrives via Socket.IO `pointcloud` events.

| Feature | Description |
|---|---|
| 2D Canvas View | HTML5 Canvas rendering of polar scan data with a distance-based color gradient (green to yellow to red) |
| 3D Canvas View | Three.js WebGL rendering with orbit controls, elevation mapping, and adjustable point size |
| View Toggle | Switch between 2D grid and 3D perspective with a single click |
| Demo Mode | Generates synthetic room-like scan data for testing without a connected drone |
| Drone Selector | Dropdown to select which drone's stream to visualize; persisted per-app in localStorage |
| Connection Status | Live indicator showing WebSocket connection state |
| Scan Statistics | Point count, valid points, min/max/avg distance, average quality |

### 3.3 Flight Telemetry

A real-time flight controller data dashboard receiving data via Socket.IO `telemetry` events. The interface is organized into six panels covering the full MAVLink and UAVCAN telemetry envelope.

| Panel | Data Fields |
|---|---|
| Attitude | Roll, pitch, yaw (degrees) with visual indicators |
| Position | Latitude, longitude, absolute and relative altitude |
| GPS | Satellite count, fix type |
| Battery (FC) | Voltage, remaining percentage |
| Battery (UAVCAN) | Voltage, current, temperature, state of charge |
| Flight Status | In-air or on-ground indicator |

### 3.4 Camera Feed (Multi-Stream)

A generic, multi-stream camera viewer where users can add as many camera sources as they want. Each stream connects to a go2rtc instance running on a companion computer, with video delivered via WebRTC (WHEP protocol) through Tailscale Funnel for sub-second latency. The Hub acts as a WHEP SDP relay — only signaling passes through the server; media flows peer-to-peer.

| Feature | Description |
|---|---|
| Multi-Stream Grid | Responsive layout: 1 column on mobile, 2 on tablet, 3 on desktop |
| Add Stream Dialog | Two tabs: "From Drone" (registered drones with active streams) and "Manual URL" (any WHEP URL) |
| Stream Widget | Per-stream tile with video, connection status, quality bars, label, and controls |
| Drag-and-Drop Reorder | Reorder stream tiles by dragging |
| Fullscreen Toggle | Expand any stream to fill the viewport |
| Per-Stream Settings | Popover to change label or switch source |
| Connection Quality | Real-time stats (bitrate, framerate, packet loss) displayed as quality bars |
| localStorage Persistence | Stream configurations persist across page reloads |

### 3.5 Flight Analytics

A post-flight log analysis tool with full ArduPilot DataFlash binary parsing running entirely in the browser. Flight logs (`.BIN` or `.log` format) are uploaded either manually through the UI or automatically from the companion computer via the REST API.

| Feature | Description |
|---|---|
| Log Management | Upload, list, and delete flight logs per drone; supports manual and API upload |
| Client-Side Parsing | DataFlash binary parser runs in the browser with no server-side processing |
| 18 Chart Types | Across 6 categories: Attitude, Navigation, Power, Vibration, Radio, EKF |
| Flight Mode Timeline | Color-coded visual timeline of mode transitions (Stabilize, AltHold, Loiter, Auto, RTL, Land, etc.) |
| GPS Track Map | Leaflet map with altitude-based color gradient polyline |
| Mode-Based Filtering | Click any flight mode segment to filter all charts to that time window |
| Brush-Select Zoom | Click-and-drag on any chart to zoom into a custom time range; all charts zoom simultaneously |
| Flight Summary | Auto-generated summary: duration, max altitude, distance, battery usage, mode breakdown |
| Summary Export | Export summary as Markdown text |
| Compare Mode | Side-by-side comparison of two flight logs |
| Instant Restore | Module-level cache preserves full parsed state across app switches without re-downloading or re-parsing |
| Notes & Media | Attach Markdown notes and media files to flight logs (stored on disk under `data/storage`) |

The 18 chart definitions span six categories:

| Category | Charts |
|---|---|
| Attitude | Roll & Pitch, Yaw, Rate Roll/Pitch/Yaw |
| Navigation | Altitude (Baro + GPS), Ground Speed, Climb Rate, GPS Accuracy (HDOP/VDOP/NSats) |
| Power | Battery Voltage & Current, Board Voltage, Current Draw |
| Vibration | Vibration X/Y/Z, Clipping Events |
| Radio | RC Input Channels, RSSI |
| EKF | Velocity Variances, Position Variances |

### 3.6 Drone Configuration

An administration panel for managing drones and their connectivity, also accessible at the `/config` route.

| Feature | Description |
|---|---|
| Drone Registry | Register new drones, edit name and ID, delete drones with cascading cleanup |
| API Key Management | Generate, revoke, reactivate, and delete API keys per drone; copy-to-clipboard |
| Connection Test | Multi-endpoint dry-run test (health, auth, pointcloud, telemetry, camera) with latency reporting |
| File Upload | Upload files to the Hub's local storage and create download jobs for the Pi (supports Python file compression) |
| Job History | View all pending, completed, and failed jobs for a drone |
| Config Script Generation | Generates ready-to-use Python relay configuration snippets |

### 3.7 Logs & OTA Updates

A four-tab interface for flight controller log management, over-the-air firmware updates, companion computer diagnostics, and remote log streaming. The companion script (`logs_ota_service.py`) bridges the flight controller and the Hub. The primary FC log access path uses HTTP via the ArduPilot [`net_webserver.lua`](https://github.com/ArduPilot/ardupilot/blob/master/libraries/AP_Scripting/applets/net_webserver.lua) applet (a Lua scripting applet that serves the FC's SD card over HTTP on port 8080), with MAVSDK/MAVFTP retained as a fallback. The `FCLogSyncer` class runs a background sync loop that downloads log files from the FC web server to a local cache on the Pi, enabling instant access for scan and download jobs without blocking the MAVLink connection.

| Feature | Description |
|---|---|
| FC Logs | Three-tier log access: local cache → HTTP via FC `net_webserver.lua` (port 8080) → MAVFTP fallback. Download `.BIN`/`.log` files to the Hub's local storage (multipart upload with base64 fallback), track progress in real-time, save completed logs to local PC via download proxy, send completed logs to Flight Analytics |
| OTA Firmware Flash | Upload `.abin`/`.apj` firmware, flash to FC via HTTP pull (Approach C with `firmware_puller.lua`), MAVLink reboot, verify via `AUTOPILOT_VERSION` git hash comparison |
| System Diagnostics | Live CPU, memory, disk, temperature gauges; systemd service status grid; network interface table |
| Remote Logs | Stream journalctl output from any companion service in a terminal-style viewer |

### 3.8 Mission Planner

Plan, fence, rally and fly ArduPilot missions on a Leaflet/OpenStreetMap map (`client/src/components/apps/mission/`). One shared plan model (`shared/mission/`) handles MAVLink compilation (ArduPilot home slot, auto takeoff/speed/RTL), validation (limits, fence geometry, waypoints vs inclusion/exclusion fences), statistics, QGroundControl `.plan` / ArduPilot `.waypoints` import-export, and survey/perimeter/orbit/spiral patterns + templates. The server (`missionsDb.ts`, `missionsRouter.ts`, migration `0002_mission_planner`) saves plans atomically with a revision guard and drives flight actions through the drone job queue: status changes only on drone-confirmed results; Arm/Start require the FC to hold the exact plan (plan hash), expire after 15 s and are never retried; Pause/RTL are handed out first and RTL cancels queued Arm/Start/Upload. On the drone, the optional `mission-planner` service (`companion_scripts/mission_planner.py`, installed next to `csu.service` by `install_mission_planner.sh`) executes them via MAVSDK 3.17.4 `mission_raw` with read-back verification.

---

## 4. App Store & App Builder

### 4.1 App Store

A discovery and installation interface for both built-in and custom apps. Built-in apps (Telemetry, Camera Feed, Flight Analytics, Logs & OTA, Mission Planner) can be installed or uninstalled with a single click. Custom apps created through the App Builder appear here once published. Per-user installation state is tracked in the `userApps` database table.

### 4.2 App Builder

A guided four-step wizard for creating custom data pipeline apps without modifying the core codebase.

**Step 1 — Data Source Selection.** The developer chooses how the app receives data. Three modes are available: `custom_endpoint` (the app gets its own REST endpoint at `/api/rest/payload/{appId}/ingest`), `stream_subscription` (subscribe to existing data streams such as pointcloud, telemetry, camera, or other custom apps), and `passthrough` (direct WebSocket passthrough without server-side parsing).

**Step 2 — Parser Upload.** The developer writes or uploads a Python `parse_payload()` function that transforms raw payloads into structured data. A companion `SCHEMA` dictionary defines output field types, units, and value ranges. The parser runs in a sandboxed Python 3.11 subprocess on the server. A test runner validates the parser against sample data before proceeding.

**Step 3 — UI Builder.** A drag-and-drop widget layout editor with a configurable grid. Available widget types include Text Display, Gauge, Line Chart, Bar Chart, LED Indicator, Map, Video, and Canvas (2D/3D point cloud). Each widget is bound to a schema field. A preview mode allows testing the layout before publishing.

**Step 4 — Publish.** The app is saved to the database with versioning and made available in the App Store.

### 4.3 App Renderer

The runtime engine that renders custom apps based on their stored UI schema. It instantiates widgets, connects them to live data via Socket.IO subscriptions or REST polling, and supports multi-stream subscriptions with field aliasing for apps that consume data from multiple sources simultaneously. The Canvas widget supports the same 2D/3D toggle as the core LidarApp, and chart widgets maintain rolling time windows.

### 4.4 App Management

An administrative view for managing installed and custom apps. Features include editing custom apps (re-opens the App Builder in edit mode), deleting apps with cascade cleanup (versions, data, user installations), viewing version history, and rolling back to previous versions.

---

## 5. Backend Architecture

### 5.1 tRPC Router Map

All client-server communication (except real-time streams and companion computer ingestion) flows through typed tRPC procedures. The following table summarizes the router structure.

| Router | Key Procedures | Auth Level |
|---|---|---|
| `auth` | `me`, `logout` | Public |
| `pointcloud` | `ingest`, `getDrones`, `getRecentScans`, `getStats` | Mixed (API key for ingest) |
| `telemetry` | `ingest`, `getRecentTelemetry` | Mixed (API key for ingest) |
| `appBuilder` | `saveApp`, `updateApp`, `deleteApp`, `listApps`, `installApp`, `uninstallApp`, `getUserApps`, `testParser`, `validateParser`, `extractSchema`, `getAvailableStreams`, `sendTestPayload`, `rollbackToVersion`, `getVersionHistory`, `getAppById` | Mixed |
| `drones` | `list`, `register`, `update`, `delete`, `generateApiKey`, `revokeApiKey`, `reactivateApiKey`, `deleteApiKey`, `updateApiKeyDescription`, `testConnection` | Protected |
| `droneJobs` | `createJob`, `getPendingJobs`, `acknowledgeJob`, `completeJob`, `getAllJobs`, `uploadFile`, `getFile`, `getFiles`, `deleteFile` | Mixed |
| `flightLogs` | `list`, `getById`, `upload`, `update`, `delete`, `uploadNotes`, `uploadMedia`, `downloadBinary` | Protected |
| `fcLogs` | `list`, `get`, `requestScan`, `requestDownload`, `sendToAnalytics`, `delete` | Protected |
| `firmware` | `list`, `get`, `upload`, `requestFlash` | Protected |
| `diagnostics` | `latest`, `history` | Protected |

Note: the `GET /api/rest/logs/fc-download/:logId` endpoint is not a tRPC procedure but a REST endpoint authenticated via session cookie (same mechanism as `protectedProcedure`). It streams the file from the Hub's local storage with `Content-Disposition: attachment` for browser download.

### 5.2 REST API Endpoints

These endpoints are designed for non-tRPC clients, primarily the companion computer's Python relay scripts. All ingest endpoints require `api_key` and `drone_id` in the request body. The server validates the key against the `apiKeys` table and verifies the drone ID matches.

| Endpoint | Method | Purpose |
|---|---|---|
| `/api/rest/health` | GET | Health check |
| `/api/rest/test-connection` | POST | Validate API key and drone ID |
| `/api/rest/pointcloud/ingest` | POST | Receive LiDAR scan data |
| `/api/rest/pointcloud/latest/:droneId` | GET | Polling fallback for latest scan |
| `/api/rest/telemetry/ingest` | POST | Receive flight telemetry |
| `/api/rest/camera/stream-register` | POST | Register WHEP URL (companion heartbeat) |
| `/api/rest/camera/stream-unregister` | POST | Unregister WebRTC stream URL |
| `/api/rest/camera/stream-status/:droneId` | GET | Get current stream URL for a drone |
| `/api/rest/camera/whep-proxy/:droneId` | POST | WHEP SDP proxy — relays WebRTC signaling to go2rtc on companion |
| `/api/rest/payload/:appId/ingest` | POST | Receive custom app payload data |
| `/api/rest/flightlog/upload` | POST | Upload flight log from companion computer |
| `/api/rest/logs/fc-list` | POST | Report discovered FC log files from MAVFTP scan |
| `/api/rest/logs/fc-progress` | POST | Update FC log download progress |
| `/api/rest/logs/fc-upload` | POST | Upload downloaded FC log content (base64) to local storage |
| `/api/rest/logs/fc-upload-multipart` | POST | Upload downloaded FC log file (multipart/form-data, preferred) |
| `/api/rest/logs/fc-download/:logId` | GET | Download proxy — streams FC log from local storage to browser |
| `/api/rest/firmware/progress` | POST | Update firmware flash progress and ArduPilot stage |
| `/api/rest/diagnostics/report` | POST | Submit system diagnostics snapshot (CPU, memory, disk, temp, services) |

### 5.3 WebSocket Events

Socket.IO handles all real-time data distribution. The server uses room-based routing: clients subscribe to specific drones, cameras, apps, or named streams, and broadcasts are scoped to those rooms.

| Event | Direction | Description |
|---|---|---|
| `subscribe` / `unsubscribe` | Client → Server | Join or leave a drone's data room |
| `subscribe_camera` / `unsubscribe_camera` | Client → Server | Join or leave a camera status room |
| `subscribe_app` / `unsubscribe_app` | Client → Server | Join or leave a custom app data room |
| `subscribe_stream` / `unsubscribe_stream` | Client → Server | Join or leave a named data stream |
| `register_companion` | Client → Server | Companion computer self-registration |
| `camera_command` | Client → Server | Forward camera command to companion |
| `pointcloud` | Server → Client | LiDAR scan data broadcast |
| `telemetry` | Server → Client | Flight telemetry broadcast |
| `camera_status` | Server → Client | Camera status broadcast |
| `camera_response` | Server → Client | Camera command response |
| `app_data` | Server → Client | Custom app parsed data broadcast |
| `pointcloud_update` / `telemetry_update` | Server → Client | Lightweight dashboard notifications |
| `subscribe_logs` / `unsubscribe_logs` | Client → Server | Join or leave a drone's logs room |
| `fc_log_progress` | Server → Client | FC log download progress update |
| `firmware_progress` | Server → Client | Firmware flash progress and stage update |
| `diagnostics` | Server → Client | Live system diagnostics snapshot |
| `log_stream_request` | Client → Server → Pi | Start or stop remote journalctl stream |
| `log_stream_line` | Pi → Server | Buffered log lines from companion journalctl |
| `log_stream` | Server → Client | Relayed log lines for browser display |

### 5.4 Database Schema

The database uses 15 tables organized around five domains: user management, drone fleet, custom apps, flight data, and logs/OTA.

| Table | Purpose | Key Fields |
|---|---|---|
| `users` | Local operator account | openId, name, email, role (user / admin) |
| `drones` | Registered drone inventory | droneId, name, lastSeen, isActive, ingestMode (push / pull), tailnetHost, streamPort |
| `apiKeys` | Per-drone authentication keys | key, droneId, description, isActive |
| `scans` | Point cloud scan metadata | droneId, timestamp, pointCount, min/max distance, avgQuality |
| `telemetry` | Flight telemetry snapshots | droneId, timestamp, telemetryData (JSON) |
| `customApps` | App Builder definitions | appId, name, dataSource, parserCode, dataSchema, uiSchema, published |
| `userApps` | Per-user app installations | userId, appId, installedAt |
| `appVersions` | App version history | appId, version, parserCode, dataSchema, uiSchema |
| `appData` | Parsed payload storage | appId, data (JSON), rawPayload (JSON) |
| `droneJobs` | Hub-to-Pi job queue | droneId, type, payload, status (pending / in_progress / completed / failed) |
| `droneFiles` | Uploaded files for drone delivery | fileId, filename, storageKey, url, droneId |
| `flightLogs` | Flight log metadata | droneId, filename, storageKey, url, format (bin / log), uploadSource (manual / api) |
| `fcLogs` | FC SD card log files | droneId, remotePath, filename, fileSize, status (discovered / downloading / uploading / completed / failed), storageKey, url |
| `firmwareUpdates` | OTA firmware uploads and flash status | droneId, filename, fileSize, storageKey, url, status (uploaded / queued / transferring / flashing / verifying / completed / failed), flashStage |
| `systemDiagnostics` | Companion computer health snapshots | droneId, cpuPercent, memoryPercent, diskPercent, cpuTempC, uptimeSeconds, services (JSON), network (JSON) |

### 5.5 File Storage (local filesystem)

All binary data is stored on the local filesystem under `data/storage` (override with `STORAGE_DIR`) and served back over `GET /files/*`. The database holds only metadata and the relative `/files/...` URLs. No file bytes are stored in database columns.

| Storage Path Pattern | Content |
|---|---|
| `drone-files/{droneId}/{fileId}-{filename}` | Files uploaded for drone delivery (scripts, configs) |
| `flight-logs/{droneId}/{nanoid}-{filename}` | ArduPilot `.BIN` or `.log` flight log files |
| `flight-logs/{droneId}/notes/{nanoid}-notes.md` | Markdown notes attached to flight logs |
| `flight-logs/{droneId}/media/{nanoid}-{filename}` | Media files (images, video) attached to flight logs |
| `fc-logs/{droneId}/{nanoid}-{filename}` | FC SD card log files downloaded via HTTP (primary) or MAVFTP (fallback) |
| `firmware/{droneId}/{nanoid}-{filename}` | Firmware files (`.abin`, `.apj`) uploaded for OTA flash |

---

## 6. Companion Computer Integration

### 6.1 Data Ingestion (Pi → Hub)

Four Python companion scripts run on the Raspberry Pi, each responsible for a specific data pipeline. All REST requests include an `api_key` and `drone_id` for authentication.

| Script | Endpoint(s) | Payload |
|---|---|---|
| `raspberry_pi_client.py` | Job polling via tRPC | Job execution, file upload, config update |
| `telemetry_forwarder.py` | `/api/rest/telemetry/ingest` | MAVLink attitude, position, GPS, battery (FC + UAVCAN via DroneCAN) |
| `logs_ota_service.py` | `/api/rest/logs/fc-list`, `fc-progress`, `fc-upload`, `/api/rest/firmware/progress`, `/api/rest/diagnostics/report` | FC log files, firmware flash stages, system diagnostics |
| `camera_stream_service.py` | `/api/rest/camera/stream-register`, `/api/rest/camera/stream-unregister` | WHEP URL registration with 5-min heartbeat (go2rtc + Tailscale funnel) |

Additionally, the LiDAR relay (part of the main relay script on the Feather companion computer) POSTs to `/api/rest/pointcloud/ingest`, and custom app payloads POST to `/api/rest/payload/{appId}/ingest`.

### 6.2 Job Execution (Hub → Pi)

A polling-based job queue enables the Hub to push tasks to the companion computer. Jobs follow a four-state lifecycle: `pending` (created by the web UI), `in_progress` (acknowledged by the Pi), then either `completed` or `failed`.

| Job Type | Handler | Description |
|---|---|---|
| `upload_file` | `raspberry_pi_client.py` | Download a file from the Hub's local storage to a target path on the Pi; supports gzip compression for Python files |
| `update_config` | `raspberry_pi_client.py` | Update configuration files on the Pi |
| `restart_service` | `raspberry_pi_client.py` | Restart a service on the Pi |
| `scan_fc_logs` | `logs_ota_service.py` | Scan FC SD card (local cache → HTTP via `net_webserver.lua` → MAVFTP fallback) and report discovered log files |
| `download_fc_log` | `logs_ota_service.py` | Download a specific FC log (local cache → HTTP → MAVFTP fallback) and upload to the Hub |
| `flash_firmware` | `logs_ota_service.py` | Download firmware from the Hub, serve via HTTP for FC pull (Approach C), MAVLink reboot, verify via `AUTOPILOT_VERSION` |

Both `raspberry_pi_client.py` and `logs_ota_service.py` poll `droneJobs.getPendingJobs` at regular intervals, acknowledge each job, execute it, and report completion or failure back to the Hub.

### 6.3 Remote data plane — Tailscale pull mode

§6.1–6.2 describe the **push** model (companion → Hub REST + job queue), the
default for benchtop/LAN. For fleets in the field — where drones and Hubs are on
different networks (4G/CGNAT) — Caribou inverts this with a **pull** data plane
over a Tailscale mesh. Each drone's `drones.ingestMode` selects the model
(`push` default / `pull`); both coexist and re-broadcast to browsers identically.

In pull mode the **drone is a tailnet service and the Hub is the client**:

| Concern | Mechanism |
|---|---|
| Transport | Drone runs a WebSocket service (`companion_scripts/hublink_service.py` reference; `HubLink.py` on the System Unit); the Hub opens an outbound connection per managed drone (`server/droneSubscriber.ts`) and feeds the same `broadcast*` + persistence path as REST ingest |
| Auth | Per-drone API key carried in the WS subprotocol (`bearer.<key>`); reachability gated by Tailscale ACLs |
| Telemetry | Same payload shape as `/telemetry/ingest`; `drone_id` injected from the connection |
| Control | Single-writer **control lease** (drone-arbitrated, TTL + heartbeat, auto-revoke on disconnect); only the lease holder's commands execute. tRPC `drones.acquireControl` / `releaseControl` / `sendCommand` / `controlStatus`; live status over the `control:<droneId>` Socket.IO room |
| Capabilities | Drones advertise a per-payload **capability manifest** (typed commands) the UI renders as forms; tRPC `drones.capabilities`, `capabilities:<droneId>` room |
| Config | Drone Configuration → **Data Plane & Control** card, or `drones.setConnection` |

Full wire contract: [Caribou_Drone_Stream_Protocol.md](Caribou_Drone_Stream_Protocol.md).
Network design (topology, ACL tags/grants, provisioning): [Tailscale_Network_Architecture.md](Tailscale_Network_Architecture.md).

---

## 7. Client-Side Architecture

### 7.1 State Management

The frontend uses a layered state management approach, with each mechanism scoped to the appropriate lifetime.

| Mechanism | Scope | Use Case |
|---|---|---|
| React `useState` | Component lifetime | UI state, form inputs, toggles |
| Module-level cache | Browser tab lifetime (survives unmount) | Flight Analytics parsed data for instant restore on app switch |
| `localStorage` | Browser session (persists across refreshes) | Selected drone per app, active tab, selected log ID |
| tRPC query cache (React Query) | React tree lifetime | Server data with automatic invalidation on mutations |
| Socket.IO subscriptions | WebSocket connection lifetime | Real-time data streams |

### 7.2 Shared Hooks

Two custom hooks are shared across multiple applications. `useAuth()` provides the current user state, login URL, and logout function. `useDroneSelection(appId)` manages per-app drone selection with localStorage persistence and automatic fallback to the first available drone when the stored value becomes stale.

### 7.3 Reusable Widget Components

Four widget components are shared between the core apps and the App Renderer for custom apps.

| Widget | Description |
|---|---|
| `PointCloudCanvas` | Three.js 3D point cloud renderer with orbit controls and elevation mapping |
| `PointCloudCanvas2D` | HTML5 Canvas 2D polar point cloud renderer with distance-based color gradient |
| `LineChartWidget` | Rolling time-series line chart with configurable data fields |
| `BarChartWidget` | Bar chart with configurable data fields |

---

## 8. Authentication & Authorization

Authentication operates on two separate planes. **User authentication** is local single-user mode: there is no login. Every request is treated as a fixed local "operator" (admin) account seeded in the `users` table on first run. Backend procedures still distinguish `protectedProcedure` / `adminProcedure` / `publicProcedure`, but the operator always satisfies them. **Companion authentication** is unchanged — each companion computer authenticates to the REST API with a per-drone API key.

**Companion computer authentication** uses per-drone API keys stored in the `apiKeys` table. Every REST ingest request must include both an `api_key` and a `drone_id`; the server validates the key and verifies the drone ID matches before processing the payload. API keys can be generated, revoked, reactivated, and deleted through the Drone Configuration interface.

---

## 9. Feature Status Summary

| Feature | Status | Notes |
|---|---|---|
| RPLidar Terrain Mapping | **Implemented** | 2D/3D views, demo mode, real-time WebSocket streaming |
| Flight Telemetry | **Implemented** | Full MAVLink + UAVCAN telemetry dashboard |
| Camera Feed (Multi-Stream) | **Implemented** | Generic multi-stream WebRTC viewer with WHEP SDP proxy, drag-and-drop grid, fullscreen, quality bars |
| Flight Analytics | **Implemented** | 18 chart types, mode timeline, GPS map, brush zoom, compare mode, instant restore |
| Drone Configuration | **Implemented** | API keys, connection test, file upload, job management, config script generation |
| App Store | **Implemented** | Install and uninstall built-in and custom apps |
| App Builder | **Implemented** | 4-step wizard: data source, parser, UI builder, publish |
| App Renderer | **Implemented** | Runtime widget rendering with multi-stream data binding |
| App Management | **Implemented** | Edit, delete, version history, rollback for custom apps |
| REST API (Pi Integration) | **Implemented** | Point cloud, telemetry, camera, custom payload, and flight log endpoints |
| Drone Job Queue | **Implemented** | Two-way Hub-to-Pi communication with file delivery |
| Logs & OTA Updates | **Implemented** | FC log scan/download (HTTP primary, MAVFTP fallback), OTA firmware flash (Approach C: FC HTTP pull + version verification), system diagnostics, remote log streaming, Send to Flight Analytics |
| Remote access (Tailscale) | **Implemented** | Single-tailnet mesh, ACL tags/grants per fleet/operator, `tailscale serve` for the Hub UI; infra in [infra/tailscale/](../../infra/tailscale/) (tailnet provisioning is operator-run) |
| Pull data plane | **Implemented** | Hub-side outbound subscriber, single-writer control lease, per-payload capability manifest (§6.3); drone-side `HubLink.py` lands with System Unit V1 |
| Desktop launcher | **Implemented** | One-click `.desktop` launcher boots the server and opens the browser (`pnpm app:install`); `pnpm app` / `app:stop` cross-platform |
| Packaged releases | **Implemented** | `pnpm package` + tag-triggered GitHub Release workflow attach a runnable tarball |
| Mission Planner | **Implemented** | Plan/fence/rally/fly; simulated-FC tested, real-aircraft bench test pending |
| Crosshair Sync | **Indicated** | Hover-linked cursors across Flight Analytics charts |
| PARM Table View | **Indicated** | Searchable ArduPilot parameter table from DataFlash logs |
