import { expect, test } from "@playwright/test";

function observePushes(page) {
  const pushes = [];
  page.on("websocket", (socket) => {
    socket.on("framereceived", ({ payload }) => {
      if (typeof payload !== "string") return;
      const [, , topic, event, body] = JSON.parse(payload);
      if (event === "highlight" || event === "fixture-probe") {
        pushes.push({ topic, event, body });
      }
    });
  });
  return pushes;
}

async function openBrowser(page, socketID, path = `/${socketID}`) {
  await page.goto(path);
  const status = page.locator("#status");
  await expect(status).toHaveText(`Joined client:${socketID}`);
  return { socket_id: socketID, window_id: await status.getAttribute("data-window-id") };
}

async function readReceipts(request) {
  const response = await request.get("/debugger/receipts");
  expect(response.ok()).toBe(true);
  return response.json();
}

test("bridges browser receipts and pushes only to the matching root", async ({
  page,
  browser,
  request,
}) => {
  const peerContext = await browser.newContext();
  try {
    const peer = await peerContext.newPage();
    const firstPushes = observePushes(page);
    const secondPushes = observePushes(peer);
    const before = await readReceipts(request);
    await page.addInitScript(() => { window.name = "\u00e9".repeat(33); });
    const receipts = await Promise.all([
      openBrowser(page, "browser-a", "/browser-a/"),
      openBrowser(peer, "browser-b"),
    ]);
    expect(receipts[0].window_id).toMatch(/^[0-9a-f-]{36}$/);

    await expect.poll(async () => {
      const seen = await readReceipts(request);
      return seen.map((receipt) => {
        const previous = before.find(({ route, socket_id }) =>
          route === receipt.route && socket_id === receipt.socket_id
        );
        return { ...receipt, count: receipt.count - (previous?.count ?? 0) };
      }).sort((a, b) => a.route.localeCompare(b.route) || a.socket_id.localeCompare(b.socket_id));
    }).toEqual([
      { ...receipts[0], route: "client:browser-a:receive", count: 1 },
      { ...receipts[1], route: "client:browser-b:receive", count: 1 },
      { ...receipts[0], route: "client:receive", count: 1 },
      { ...receipts[1], route: "client:receive", count: 1 },
    ]);

    const result = await request.post("/operator/highlight/root-a", {
      headers: { "content-type": "application/json" },
    });
    expect(result.status()).toBe(204);

    const probe = { root_id: "root-a" };
    for (const target of [page, peer]) {
      await expect(target.locator("#probe")).toHaveText(JSON.stringify(probe));
    }

    // Both clients have processed a push sent after the single highlight.
    const highlight = {
      attr: "id",
      val: "fixture",
      type: "LiveView",
      module: "Fixture",
      id_key: "PID",
      id_value: "root-a",
    };
    expect(firstPushes).toEqual([
      { topic: "client:browser-a", event: "highlight", body: highlight },
      { topic: "client:browser-a", event: "fixture-probe", body: probe },
    ]);
    expect(secondPushes).toEqual([
      { topic: "client:browser-b", event: "fixture-probe", body: probe },
    ]);
    await expect(page.locator("#highlight")).not.toBeEmpty();
    await expect(peer.locator("#highlight")).toBeEmpty();
  } finally {
    await peerContext.close();
  }
});

test("rejects a fixture socket with the other browser's root ID", async ({ page }) => {
  await page.goto("/");
  const rejection = await page.evaluate(async () => {
    const { Socket } = await import("/vendor/phoenix.mjs");
    const socket = new Socket("/client", {
      params: { socketID: "browser-a", rootSocketIDs: ["root-b"] },
    });
    socket.connect();
    try {
      return await new Promise((resolve, reject) => {
        socket.channel("client:browser-a").join()
          .receive("error", resolve)
          .receive("ok", () => reject(new Error("Unexpected join success")))
          .receive("timeout", () => reject(new Error("Join timed out")));
      });
    } finally {
      socket.disconnect();
    }
  });
  expect(rejection).toEqual({ reason: "invalid fixture route" });
});
