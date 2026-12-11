import { defineConfig } from "@playwright/test";

const baseURL = "http://127.0.0.1:8110";

export default defineConfig({
  testDir: "./e2e",
  workers: 1,
  use: { baseURL },
  webServer: {
    command: "gleam run",
    url: baseURL,
    timeout: 60_000,
  },
});
