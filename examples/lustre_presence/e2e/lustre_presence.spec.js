// @ts-check
import { test, expect } from "@playwright/test";

/** @param {import("@playwright/test").Page} page */
function captureFrames(page) {
  /** @type {any[]} */
  const frames = [];
  page.on("websocket", (socket) => {
    socket.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString());
      if (frame[2] === "page:dashboard") frames.push(frame);
    });
  });
  return frames;
}

/** @param {import("@playwright/test").Page} page
 * @param {string} id */
async function login(page, id) {
  await page.goto(`/login/${id}`);
  await expect(page.locator("#connection-status")).toHaveText("Connected");
  await expect(page.getByRole("alert")).toHaveCount(0);
}

test("authenticated Lustre pages show snapshots, avatars, and join/leave diffs", async ({ page, browser }) => {
  const firstFrames = captureFrames(page);
  await login(page, "ada");
  await expect.poll(() => firstFrames.some((frame) => frame[3] === "presence_state")).toBe(true);
  await expect(page.getByRole("list", { name: "Online users" })).toHaveText("Ada Lovelace");
  await expect(page.locator("main img")).toHaveAttribute("src", "/static/ada.svg");
  expect(firstFrames.find((frame) => frame[3] === "phx_reply")[4]).toEqual({
    status: "ok", response: { user_id: "ada", name: "Ada Lovelace" },
  });
  const initial = firstFrames.find((frame) => frame[3] === "presence_state")[4];
  expect(initial.ada.metas).toEqual([{
    name: "Ada Lovelace", avatar_url: "/static/ada.svg", phx_ref: expect.any(String),
  }]);
  expect(initial.ada.metas[0].phx_ref).not.toBe("");
  expect(await page.evaluate(() => document.cookie)).not.toContain("beryl_session");

  const secondContext = await browser.newContext();
  try {
    const second = await secondContext.newPage();
    const secondFrames = captureFrames(second);
    await login(second, "grace");
    await expect.poll(() => secondFrames.some((frame) => frame[3] === "presence_state")).toBe(true);
    for (const current of [page, second]) {
      await expect(current.getByRole("list", { name: "Online users" })).toHaveText("Ada LovelaceGrace Hopper");
      await expect(current.locator('img[src="/static/grace.svg"]')).toBeVisible();
    }
    const snapshot = secondFrames.find((frame) => frame[3] === "presence_state")[4];
    expect(Object.keys(snapshot).sort()).toEqual(["ada", "grace"]);
    const grace = snapshot.grace.metas[0];
    expect(grace).toEqual({
      name: "Grace Hopper", avatar_url: "/static/grace.svg", phx_ref: expect.any(String),
    });
    expect(grace.phx_ref).not.toBe(initial.ada.metas[0].phx_ref);
    await expect.poll(() => firstFrames.some((frame) =>
      frame[3] === "presence_diff" && frame[4].joins.grace?.metas[0].phx_ref === grace.phx_ref,
    )).toBe(true);
    await second.getByRole("button", { name: "Disconnect" }).click();
    await expect(second.locator("#connection-status")).toHaveText("Disconnected");
    await expect(page.getByRole("list", { name: "Online users" })).toHaveText("Ada Lovelace");
    await expect.poll(() => firstFrames.some((frame) =>
      frame[3] === "presence_diff" && frame[4].leaves.grace?.metas[0].phx_ref === grace.phx_ref,
    )).toBe(true);
  } finally {
    await secondContext.close();
  }
});

test("a same-user tab has its own reference and channel leave keeps the socket usable", async ({ page, context }) => {
  const firstFrames = captureFrames(page);
  await login(page, "ada");
  await expect.poll(() => firstFrames.some((frame) => frame[3] === "presence_state")).toBe(true);
  const firstReference = firstFrames.find((frame) => frame[3] === "presence_state")[4].ada.metas[0].phx_ref;
  const second = await context.newPage();
  const secondFrames = captureFrames(second);
  try {
    await login(second, "ada");
    await expect.poll(() => secondFrames.some((frame) => frame[3] === "presence_state")).toBe(true);
    const metas = secondFrames.find((frame) => frame[3] === "presence_state")[4].ada.metas;
    expect(metas).toHaveLength(2);
    expect(new Set(metas.map((meta) => meta.phx_ref)).size).toBe(2);
    const secondReference = metas.find((meta) => meta.phx_ref !== firstReference).phx_ref;
    await second.close();
    await expect.poll(() => firstFrames.some((frame) =>
      frame[3] === "presence_diff" && frame[4].leaves.ada?.metas[0].phx_ref === secondReference,
    )).toBe(true);
    await expect(page.getByRole("list", { name: "Online users" })).toHaveText("Ada Lovelace");

    const result = await page.evaluate(async (firstReference) => {
      const socket = new WebSocket(`ws://${location.host}/socket/websocket?vsn=2.0.0`);
      return await new Promise((resolve, reject) => {
        const timeout = setTimeout(() => { socket.close(); reject(new Error("Channel leave timed out")); }, 5000);
        let reference;
        socket.onopen = () => socket.send(JSON.stringify(["raw", "1", "page:dashboard", "phx_join", {}]));
        socket.onerror = () => { clearTimeout(timeout); reject(new Error("Authenticated socket failed")); };
        socket.onmessage = ({ data }) => {
          const frame = JSON.parse(data);
          if (frame[3] === "presence_state") {
            reference = frame[4].ada.metas.find((meta) => meta.phx_ref !== firstReference).phx_ref;
            socket.send(JSON.stringify(["raw", "2", "page:dashboard", "phx_leave", {}]));
          } else if (frame[1] === "2" && frame[3] === "phx_reply") {
            socket.send(JSON.stringify([null, "3", "phoenix", "heartbeat", {}]));
          } else if (frame[1] === "3" && frame[3] === "phx_reply") {
            clearTimeout(timeout);
            socket.close();
            resolve({ reference, heartbeat: frame[4].status });
          }
        };
      });
    }, firstReference);
    expect(result.heartbeat).toBe("ok");
    await expect.poll(() => firstFrames.some((frame) =>
      frame[3] === "presence_diff" && frame[4].leaves.ada?.metas[0].phx_ref === result.reference,
    )).toBe(true);
    await expect(page.getByRole("list", { name: "Online users" })).toHaveText("Ada Lovelace");
  } finally {
    if (!second.isClosed()) await second.close();
  }
});

test("missing and tampered sessions cannot upgrade to a WebSocket", async ({ page, context }) => {
  await page.goto("/");
  await expect(page.getByRole("heading", { name: "Sign in" })).toBeVisible();
  for (const tampered of [false, true]) {
    if (tampered) {
      await context.addCookies([{
        name: "beryl_session", value: "not-a-valid-token", url: "http://localhost:8002",
      }]);
    }
    const opened = await page.evaluate(() => new Promise((resolve, reject) => {
      const socket = new WebSocket(`ws://${location.host}/socket/websocket?vsn=2.0.0`);
      const timeout = setTimeout(() => { socket.close(); reject(new Error("Upgrade check timed out")); }, 5000);
      socket.onopen = () => { clearTimeout(timeout); socket.close(); resolve(true); };
      socket.onerror = () => { clearTimeout(timeout); resolve(false); };
    }));
    expect(opened).toBe(false);
  }
  await expect(page.locator("#app")).toHaveCount(0);
});
