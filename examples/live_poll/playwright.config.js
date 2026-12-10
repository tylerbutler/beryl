// @ts-check
import { defineConfig } from "@playwright/test";

const step = process.env.LIVE_POLL_STEP === "4" ? 4 : 5;
const port = 8100 + step;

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
    command: `gleam run -m live_poll/step_0${step}`,
    url: `http://localhost:${port}`,
    reuseExistingServer: false,
    timeout: 30_000,
  },
});
