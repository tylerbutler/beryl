import { defineConfig } from "@playwright/test";

export default defineConfig({
  testDir: "./e2e",
  use: { baseURL: "http://127.0.0.1:8106" },
  webServer: {
    command: "gleam run",
    url: "http://127.0.0.1:8106/healthz",
    timeout: 60_000,
  },
});
