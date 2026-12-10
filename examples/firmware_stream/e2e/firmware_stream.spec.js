import { expect, test } from "@playwright/test";
import { Socket } from "phoenix";

const token = "firmware-fixture";
const headers = { authorization: `Bearer ${token}` };

function join(channel) {
  return new Promise((resolve, reject) => {
    channel.join(3000)
      .receive("ok", (payload) => resolve({ status: "ok", payload }))
      .receive("error", (payload) => resolve({ status: "error", payload }))
      .receive("timeout", () => reject(new Error(`Join timed out: ${channel.topic}`)));
  });
}

test("revokes one device without replacing the Phoenix socket", async ({ request, baseURL }) => {
  const endpoint = "/events-socket/websocket?vsn=2.0.0";
  expect((await request.get(endpoint)).status()).toBe(403);
  expect((await request.get(`${endpoint}&token=invalid`)).status()).toBe(403);
  expect((await request.post("/fixture/revoke/alpha")).status()).toBe(403);

  const stream = new Socket(`${baseURL.replace(/^http/, "ws")}/events-socket`, {
    params: { token },
  });
  const alpha = stream.channel("device:alpha");
  const beta = stream.channel("device:beta");
  const alphaEvents = [];
  const betaEvents = [];
  const closes = [];
  const errors = [];
  let opens = 0;
  let disconnects = 0;
  alpha.on("firmware_update", (payload) => alphaEvents.push(payload));
  beta.on("firmware_update", (payload) => betaEvents.push(payload));
  for (const channel of [alpha, beta]) {
    channel.onClose(() => closes.push(channel.topic));
    channel.onError(() => errors.push(channel.topic));
  }
  stream.onOpen(() => opens++);
  stream.onClose(() => disconnects++);

  async function publish(device, stage, admitted) {
    const response = await request.post(`/fixture/progress/${device}/${stage}`, { headers });
    expect(response.status()).toBe(200);
    expect(await response.json()).toEqual({ admitted, errors: [] });
  }

  async function subscriptions() {
    const response = await request.get("/fixture/subscriptions", { headers });
    expect(response.status()).toBe(200);
    const rows = await response.json();
    return rows.map(({ device }) => device).sort();
  }

  stream.connect();
  try {
    const joined = { status: "ok", payload: {} };
    expect(await Promise.all([join(alpha), join(beta)])).toEqual([joined, joined]);
    expect(await subscriptions()).toEqual(["alpha", "beta"]);
    const originalConnection = stream.conn;
    expect(originalConnection).toBeInstanceOf(WebSocket);

    await publish("alpha", "downloading", 1);
    await publish("beta", "received", 1);
    await expect.poll(() => [alphaEvents, betaEvents]).toEqual([
      [{ stage: "downloading", percent: 45 }],
      [{ stage: "received", percent: null }],
    ]);

    const revoked = await request.post("/fixture/revoke/alpha", { headers });
    expect(revoked.status()).toBe(202);
    expect(await revoked.json()).toEqual({
      access: "revoked",
      notifications: [{ status: "admitted", error: null }],
    });
    await expect.poll(() => closes).toEqual(["device:alpha"]);
    await expect.poll(subscriptions).toEqual(["beta"]);

    await publish("alpha", "completed", 0);
    await publish("beta", "updating", 1);
    await expect.poll(() => betaEvents.slice(1)).toEqual([{ stage: "updating", percent: 80 }]);

    const rejoin = stream.channel("device:alpha");
    try {
      expect(await join(rejoin)).toEqual({
        status: "error",
        payload: { reason: "unauthorized" },
      });
    } finally {
      rejoin.leave();
    }
    expect(await subscriptions()).toEqual(["beta"]);
    await publish("beta", "completed", 1);
    await expect.poll(() => betaEvents.slice(2)).toEqual([{ stage: "completed", percent: null }]);
    expect(alphaEvents).toEqual([{ stage: "downloading", percent: 45 }]);
    expect(closes).toEqual(["device:alpha"]);
    expect(errors).toEqual([]);
    expect(beta.isJoined()).toBe(true);
    expect(stream.conn).toBe(originalConnection);
    expect(opens).toBe(1);
    expect(disconnects).toBe(0);
  } finally {
    await new Promise((resolve) => stream.disconnect(resolve));
  }
  await expect.poll(subscriptions).toEqual([]);
});
