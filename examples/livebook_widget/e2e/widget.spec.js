import { readFile } from "node:fs/promises";
import { expect, test } from "@playwright/test";

test("the pinned Livebook client initializes and downloads a scoped binary push", async ({ page }) => {
  let joinRef;
  const sent = [];
  const received = [];
  const binary = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/socket/websocket") return;
    socket.on("framesent", ({ payload }) => {
      if (typeof payload !== "string") return;
      const frame = JSON.parse(payload);
      sent.push(frame);
      if (frame[2] === "js_view" && frame[3] === "phx_join") joinRef = frame[0];
    });
    socket.on("framereceived", ({ payload }) => {
      if (typeof payload === "string") received.push(JSON.parse(payload));
      else binary.push(payload);
    });
  });

  await page.goto("/");
  await expect(page.getByRole("status")).toHaveText("Widget ready");
  expect(joinRef).toBeTruthy();
  expect(received).toContainEqual([
    joinRef, null, "js_view", "init:fixture-ref:download-widget",
    { root: [[true], { filename: "widget.bin", label: "Download" }] },
  ]);

  const downloadEvent = page.waitForEvent("download");
  await page.getByRole("button", { name: "Download" }).click();
  const download = await downloadEvent;
  expect(download.suggestedFilename()).toBe("widget.bin");
  const bytes = Buffer.from([0, 255, 128, 13, 10]);
  expect(await readFile(await download.path())).toEqual(bytes);

  expect(binary).toHaveLength(1);
  const topic = Buffer.from("js_view");
  const event = Buffer.from("event:fixture-ref");
  const scope = Buffer.from(joinRef);
  const header = Buffer.from([0, scope.length, topic.length, event.length]);
  const annotation = Buffer.from('[["download_content"],{}]');
  const size = Buffer.alloc(4);
  size.writeUInt32BE(annotation.length);
  expect(binary[0]).toEqual(Buffer.concat([header, scope, topic, event, size, annotation, bytes]));

  await page.getByRole("button", { name: "Leave channel" }).click();
  await expect(page.getByRole("status")).toHaveText("Channel left");
  const leave = sent.find((frame) => frame[3] === "phx_leave");
  expect(leave).toBeDefined();
  await expect.poll(() => received).toContainEqual([
    joinRef, leave[1], "js_view", "phx_reply", { status: "ok", response: {} },
  ]);
});

test("the fixture page disables downloads when the actor is unavailable", async ({ page }) => {
  let peer;
  let joinRef;
  await page.routeWebSocket("**/socket/websocket?*", (route) => {
    peer = route;
    const server = route.connectToServer();
    route.onMessage((frame) => {
      if (typeof frame === "string") {
        const [scope, , topic, event] = JSON.parse(frame);
        if (topic === "js_view" && event === "phx_join") joinRef = scope;
      }
      server.send(frame);
    });
  });

  await page.goto("/");
  await expect(page.getByRole("button", { name: "Download" })).toBeEnabled();
  peer.send(JSON.stringify([
    joinRef, null, "js_view", "event:fixture-ref", { root: [["unavailable"], null] },
  ]));
  await expect(page.getByRole("status")).toHaveText("Widget unavailable");
  await expect(page.getByRole("button", { name: "Download" })).toBeDisabled();
});
