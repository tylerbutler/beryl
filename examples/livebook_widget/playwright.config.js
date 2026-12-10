import { defineConfig } from "@playwright/test";

const port = 8011;
const baseURL = `http://127.0.0.1:${port}`;

export default defineConfig({
  testDir: "./e2e",
  use: { baseURL },
  webServer: {
    command: "pnpm build && gleam run",
    url: baseURL,
    env: { PORT: `${port}` },
  },
});
