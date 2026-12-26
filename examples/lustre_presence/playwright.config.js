// @ts-check
import { defineConfig } from "@playwright/test";

export default defineConfig({
  testDir: "./e2e",
  timeout: 30_000,
  retries: 0,
  workers: 1,
  use: {
    baseURL: "http://localhost:8002",
    headless: true,
    browserName: "chromium",
  },
  webServer: {
    command: "pnpm start",
    url: "http://localhost:8002",
    reuseExistingServer: false,
    timeout: 120_000,
  },
});
