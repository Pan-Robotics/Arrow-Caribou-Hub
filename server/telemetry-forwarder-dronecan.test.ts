/**
 * DroneCAN participation of companion_scripts/telemetry_forwarder.py
 * (ported from Quiver Hub, Arrow-air/project-quiver#285).
 */
import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import path from "node:path";

const source = readFileSync(path.resolve(import.meta.dirname, "..", "companion_scripts", "telemetry_forwarder.py"), "utf8");

describe("telemetry_forwarder.py DroneCAN node", () => {
  it("advertises MODE_OPERATIONAL so the FC's DroneCAN prearm check passes", () => {
    expect(source).toContain("def uavcan_operational_mode()");
    expect(source).toContain("NodeStatus().MODE_OPERATIONAL");
    expect(source).toMatch(/dronecan\.node\.Node\(\s*driver, node_id=validate_uavcan_node_id\(UAVCAN_NODE_ID\), mode=uavcan_operational_mode\(\)\)/);
    // No node is created without an explicit mode.
    expect(source.match(/dronecan\.node\.Node\(/g)?.length).toBe(1);
  });

  it("refuses a bridge node ID that collides with a per-arm BMS (10-15) or ESC (20-25)", () => {
    expect(source).toContain("def validate_uavcan_node_id(node_id)");
    expect(source).toContain("if node_id in ARM_BMS_NODE_IDS or node_id in ARM_ESC_NODE_IDS:");
    expect(source).toContain("UAVCAN_NODE_ID = int(os.getenv('UAVCAN_NODE_ID', '111'))");
  });
});
