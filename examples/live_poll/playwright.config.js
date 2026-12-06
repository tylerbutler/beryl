// @ts-check
import { defineConfig } from "@playwright/test";

const raw = process.env.LIVE_POLL_MODE === "raw";
const port = raw ? 8103 : 8104;

export default defineConfig({
  testDir: "./e2e",
  timeout: 30_000,
  retries: 0,
  workers: 1,
  use: {
    baseURL: `http://localhost:${port}`,
    headless: true,
    browserName: "chromium",
  },
  webServer: {
    command: `gleam run -m live_poll/step_0${raw ? 3 : 4}`,
    url: `http://localhost:${port}`,
    reuseExistingServer: false,
    timeout: 30_000,
  },
});
