/**
 * Static checks of the drone-side Mission Planner stack as shipped for the
 * Caribou System Unit (runs on every OS; the behavioural tests of
 * mission_planner.py live in companion-mission-planner.test.ts and need Linux).
 */
import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import path from "node:path";

const dir = path.resolve(import.meta.dirname, "..", "companion_scripts");
const read = (name: string) => readFileSync(path.join(dir, name), "utf8");

describe("Mission Planner drone stack (CSU)", () => {
  const installer = read("install_mission_planner.sh");
  const template = read("companion-config.example");
  const requirements = read("requirements-mission.txt");

  it("ships every file the installer requires, LF only", () => {
    for (const name of ["mission_planner.py", "companion_config.py", "installer_support.py", "companion-config.example", "requirements-mission.txt", "install_mission_planner.sh"]) {
      expect(read(name).includes("\r"), name).toBe(false);
      expect(installer).toContain(name);
    }
  });

  it("pins legacy MAVSDK 3.17.4 in its own venv, never the CSU venv", () => {
    expect(requirements).toMatch(/^mavsdk==3\.17\.4$/m);
    expect(installer).toContain('VENV="$INSTALL_DIR/.venv"');
    expect(installer).not.toContain("Caribou-System-Unit/.venv");
    expect(installer).not.toContain("--break-system-packages");
  });

  it("uses a MAVLink endpoint distinct from csu.service (:14540) and logs-ota (:14550)", () => {
    expect(installer).toContain("udpin://0.0.0.0:14560");
    expect(template).toMatch(/^MISSION_FC_CONNECTION=udpin:\/\/0\.0\.0\.0:14560$/m);
    expect(template).toMatch(/^MAVLINK_UDP_PORT=14540$/m);
    expect(template).toMatch(/^FC_CONNECTION=udpin:\/\/0\.0\.0\.0:14550$/m);
    // Refuses to reuse a link another service holds.
    expect(installer).toContain("is already used by another service");
  });

  it("matches the CSU network plan (FC .10, CM5 .15)", () => {
    expect(template).toMatch(/^FC_IP=192\.168\.144\.10$/m);
    expect(template).toMatch(/^COMPANION_IP=192\.168\.144\.15$/m);
  });

  it("inherits identity from caribou-csu.env and keeps secrets off command lines", () => {
    expect(installer).toContain('CSU_ENV_FILE="$USER_HOME/caribou-csu.env"');
    expect(installer).toContain("EnvironmentFile=${CSU_ENV_FILE}");
    expect(installer).toContain("EnvironmentFile=${MISSION_ENV}");
    expect(installer).not.toMatch(/--api-key/);
    expect(installer).toContain('install -m 0600 -o "$SERVICE_USER" -g "$SERVICE_USER" /dev/null "$MISSION_ENV"');
  });

  it("allows plain HTTP only to tailnet/private Hub addresses", () => {
    expect(installer).toContain("*.ts.net");
    expect(installer).toContain("Refusing plain HTTP to a public Hub address");
  });
});
