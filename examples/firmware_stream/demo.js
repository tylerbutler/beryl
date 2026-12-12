import { Socket } from "phoenix";

const host = "127.0.0.1:8106";
const token = "firmware-fixture";
const timeout = 3000;
const socket = new Socket(`ws://${host}/events-socket`, { params: { token } });

function join(channel) {
  return new Promise((resolve, reject) => {
    channel.join(timeout)
      .receive("ok", () => resolve({ status: "ok" }))
      .receive("error", ({ reason }) => resolve({ status: "error", reason }))
      .receive("timeout", () => reject(
        new Error(`Join timed out for ${channel.topic}. Is gleam run running?`),
      ));
  });
}

async function post(path) {
  const response = await fetch(`http://${host}/fixture/${path}`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}` },
    signal: AbortSignal.timeout(timeout),
  });
  const body = await response.text();
  if (!response.ok) {
    throw new Error(`${path}: HTTP ${response.status} ${body}`);
  }
}

async function observe(channel, event, action) {
  let reference;
  let timer;
  try {
    const observed = new Promise((resolve, reject) => {
      reference = channel.on(event, resolve);
      timer = setTimeout(() => reject(
        new Error(`No ${event} received on ${channel.topic}`),
      ), timeout);
    });
    const [payload] = await Promise.all([observed, action()]);
    return payload;
  } finally {
    clearTimeout(timer);
    channel.off(event, reference);
  }
}

async function publish(channel, device, stage) {
  const progress = await observe(channel, "firmware_update", () =>
    post(`progress/${device}/${stage}`));
  const percent = progress.percent === null ? "" : ` (${progress.percent}%)`;
  console.log(`${channel.topic}: ${progress.stage}${percent}`);
}

try {
  socket.connect();
  const alpha = socket.channel("device:alpha");
  const beta = socket.channel("device:beta");
  for (const channel of [alpha, beta]) {
    const result = await join(channel);
    if (result.status !== "ok") {
      throw new Error(`Cannot join ${channel.topic}: ${result.reason}. Restart the fixture to reset access.`);
    }
    console.log(`Joined ${channel.topic}`);
  }
  const connection = socket.conn;

  await publish(alpha, "alpha", "downloading");
  await publish(beta, "beta", "received");
  console.log("Revoking access to device:alpha");
  await observe(alpha, "phx_close", () => post("revoke/alpha"));
  console.log("Closed device:alpha");

  await publish(beta, "beta", "updating");
  if (socket.conn !== connection) {
    throw new Error("The WebSocket was replaced during revocation");
  }
  console.log("device:beta is still streaming on the original WebSocket");

  const rejoin = socket.channel("device:alpha");
  try {
    const result = await join(rejoin);
    if (result.status !== "error" || result.reason !== "unauthorized") {
      throw new Error("Expected the device:alpha rejoin to be denied");
    }
    console.log(`Rejoin denied for ${rejoin.topic}: ${result.reason}`);
  } finally {
    rejoin.leave();
  }
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
} finally {
  await new Promise((resolve) => socket.disconnect(resolve));
}
