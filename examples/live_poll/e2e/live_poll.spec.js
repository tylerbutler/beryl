// @ts-check
import { test, expect } from "@playwright/test";

const phoenixUrl = "https://unpkg.com/phoenix@1.7.20/priv/static/phoenix.js";

test("reordered snapshots and callbacks cannot overwrite the current poll", async ({ page }) => {
  await page.route(phoenixUrl, route => route.fulfill({
    contentType: "application/javascript",
    body: `
      window.pollChannels = []
      class Push {
        callbacks = {}
        receive(status, callback) { this.callbacks[status] = callback; return this }
      }
      class Channel {
        events = {}
        pushes = []
        on(event, callback) { this.events[event] = callback }
        join() { return this.joinPush = new Push() }
        push(event) {
          const push = new Push()
          this.pushes.push({ event, push })
          return push
        }
      }
      window.Phoenix = { Socket: class {
        connect() {}
        disconnect() {}
        channel(topic) {
          const channel = new Channel()
          if (topic.startsWith('poll:')) window.pollChannels.push(channel)
          return channel
        }
      } }
    `,
  }));
  await page.goto("/");
  await page.locator("#join").click();
  await page.evaluate(() => {
    const channel = window.pollChannels[0];
    channel.joinPush.callbacks.ok();
    const snapshot = (revision, gleam, open = true, generation = 1) =>
      ({ generation, revision, gleam, erlang: 0, open, question: "Test poll" });
    window.pollSnapshot = snapshot;
    channel.pushes[0].push.callbacks.ok(snapshot(0, 0));
    channel.events.poll_state(snapshot(2, 2));
    channel.events.poll_state(snapshot(1, 1));
    // Duplicate revisions are ignored too.
    channel.events.poll_state(snapshot(2, 99));
  });
  await expect(page.locator("#counts")).toHaveText("Gleam 2 / Erlang 0");
  await page.getByRole("button", { name: "Vote Gleam", exact: true }).click();
  await page.evaluate(() => {
    const channel = window.pollChannels[0];
    channel.events.poll_closed(window.pollSnapshot(3, 2, false));
    channel.events.poll_state(window.pollSnapshot(1, 1));
    channel.pushes.at(-1).push.callbacks.ok(window.pollSnapshot(2, 2));
    // A reply from an older get_state must not reopen the poll either.
    channel.pushes[0].push.callbacks.ok(window.pollSnapshot(0, 0));
  });
  await expect(page.locator("#counts")).toHaveText("Gleam 2 / Erlang 0");
  await expect(page.locator("#status")).toHaveText("Poll closed");
  await expect(page.getByRole("button", { name: "Vote Gleam", exact: true })).toBeDisabled();

  await page.locator("#room").fill("replacement");
  await page.locator("#join").click();
  await page.evaluate(() => window.pollChannels[1].joinPush.callbacks.ok());
  await expect(page.getByRole("button", { name: "Vote Gleam", exact: true })).toBeDisabled();
  await page.evaluate(() => {
    const old = window.pollChannels[0];
    const current = window.pollChannels[1];
    // A broadcast cannot choose the generation before the correlated reply.
    current.events.poll_state(window.pollSnapshot(8, 8, true, 1));
    current.pushes[0].push.callbacks.ok(window.pollSnapshot(0, 0, true, 2));
    old.events.poll_closed(window.pollSnapshot(4, 8, false));
    old.pushes[0].push.callbacks.ok(window.pollSnapshot(5, 9));
    old.pushes.at(-1).push.callbacks.error({ reason: "old error" });
    old.joinPush.callbacks.ok();
    current.events.poll_state(window.pollSnapshot(6, 10, true, 1));
  });
  await expect(page.locator("#counts")).toHaveText("Gleam 0 / Erlang 0");
  await expect(page.locator("#status")).toHaveText("Poll open");
  await expect(page.getByRole("button", { name: "Vote Gleam", exact: true })).toBeEnabled();

  // Phoenix reuses a channel on automatic reconnect; a new generation may start.
  await page.evaluate(() => {
    const current = window.pollChannels[1];
    current.joinPush.callbacks.ok();
    current.events.poll_closed(window.pollSnapshot(9, 8, false, 2));
    current.pushes[0].push.callbacks.ok(window.pollSnapshot(10, 9, false, 2));
    // Preserve a current-generation update that beats the initial reply.
    current.events.poll_state(window.pollSnapshot(3, 3, true, 3));
    current.events.poll_state(window.pollSnapshot(1, 1, true, 3));
    current.pushes.at(-1).push.callbacks.ok(window.pollSnapshot(0, 0, true, 3));
  });
  await expect(page.locator("#counts")).toHaveText("Gleam 3 / Erlang 0");
  await expect(page.getByRole("button", { name: "Vote Gleam", exact: true })).toBeEnabled();

  for (const failure of ["error", "timeout"]) {
    await page.evaluate(failure => {
      const current = window.pollChannels[1];
      current.joinPush.callbacks.ok();
      current.pushes.at(-1).push.callbacks[failure]({ reason: "sync failed" });
      current.events.poll_state(window.pollSnapshot(20, 20, true, 4));
      // A late reply may recover, but must not replay post-failure broadcasts.
      current.pushes.at(-1).push.callbacks.ok(window.pollSnapshot(0, 0, true, 4));
    }, failure);
    await expect(page.locator("#counts")).toHaveText("Gleam 0 / Erlang 0");
  }
});

test("voting, presence, guide tip, closure, reconnect and a new room use authoritative snapshots", async ({ page, context, request }) => {
  const peer = await context.newPage();
  const room = `poll-${Date.now()}`;
  await page.goto("/");
  await page.locator("#room").fill(room);
  await page.locator("#join").click();
  await expect(page.locator("#status")).toHaveText("Poll open");
  await expect(page.locator("#viewers")).toHaveText("Viewers online: 1");
  await expect(page.locator("#tip")).toContainText("second channel handler");

  await peer.goto("/");
  await peer.locator("#room").fill(room);
  await peer.locator("#join").click();
  await expect(peer.locator("#status")).toHaveText("Poll open");
  for (const tab of [page, peer]) {
    await expect(tab.locator("#viewers")).toHaveText("Viewers online: 2");
  }

  await page.getByRole("button", { name: "Vote Gleam", exact: true }).click();
  for (const tab of [page, peer]) {
    await expect(tab.locator("#counts")).toHaveText("Gleam 1 / Erlang 0");
  }
  await peer.getByRole("button", { name: "Vote Erlang", exact: true }).click();
  for (const tab of [page, peer]) {
    await expect(tab.locator("#counts")).toHaveText("Gleam 1 / Erlang 1");
  }
  await page.locator("#close").click();
  for (const tab of [page, peer]) {
    await expect(tab.locator("#status")).toHaveText("Poll closed");
    await expect(tab.getByRole("button", { name: "Vote Gleam", exact: true })).toBeDisabled();
  }
  await page.locator("#join").click();
  await expect(page.locator("#status")).toHaveText("Poll closed");
  await expect(page.locator("#counts")).toHaveText("Gleam 1 / Erlang 1");
  await expect(page.getByRole("button", { name: "Vote Gleam", exact: true })).toBeDisabled();

  // Closing the second tab removes its presence entry automatically.
  await peer.close();
  await expect(page.locator("#viewers")).toHaveText("Viewers online: 1");

  await page.locator("#room").fill(`${room}-new`);
  await page.locator("#join").click();
  await expect(page.locator("#status")).toHaveText("Poll open");
  await expect(page.locator("#counts")).toHaveText("Gleam 0 / Erlang 0");
  await expect(page.locator("#viewers")).toHaveText("Viewers online: 1");
  await page.evaluate(() => window.livePoll.push("vote", { option: "erlang" }));
  await expect(page.locator("#counts")).toHaveText("Gleam 0 / Erlang 1");

  const health = await request.get("/healthz");
  if (process.env.LIVE_POLL_STEP === "4") {
    expect(health.status()).toBe(404);
  } else {
    expect(health.status()).toBe(200);
    expect(await health.text()).toBe("ok");
  }
});
