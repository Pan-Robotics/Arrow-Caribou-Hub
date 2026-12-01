import { defineConfig } from "vitest/config";
import path from "path";

export default defineConfig({
  root: path.resolve(import.meta.dirname),
  // Mirror the path aliases from vite.config.ts so server tests that import
  // modules using "@shared/..." / "@/..." resolve correctly under Vitest.
  resolve: {
    alias: {
      "@": path.resolve(import.meta.dirname, "client", "src"),
      "@shared": path.resolve(import.meta.dirname, "shared"),
      "@assets": path.resolve(import.meta.dirname, "attached_assets"),
    },
  },
  test: {
    environment: "node",
    include: ["server/**/*.test.ts", "server/**/*.spec.ts"],
    // The companion-* suites exercise the drone side (bash installers, the
    // drone's Python services) and need a Linux userland; they run on Linux
    // (and in the Linux release job) whatever OS the Hub runs on.
    exclude:
      process.platform === "win32"
        ? ["**/node_modules/**", "server/companion-*.test.ts"]
        : ["**/node_modules/**"],
  },
});
