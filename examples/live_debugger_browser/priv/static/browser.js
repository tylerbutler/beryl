// Adapted from LiveDebugger's socket setup and window notification for this fixture.
// Copyright 2025 Software Mansion. Apache-2.0; see the example's LICENSE.
import { Socket } from "/vendor/phoenix.mjs";

const socketID = location.pathname.replace(/^\/+|\/+$/g, "");
const rootSocketIDs = [socketID.replace("browser-", "root-")];
const socket = new Socket("/client", { params: { socketID, rootSocketIDs } });
const channel = socket.channel(`client:${socketID}`);
const status = document.querySelector("#status");

channel.on("highlight", (payload) => {
  document.querySelector("#highlight").textContent = JSON.stringify(payload);
});
channel.on("fixture-probe", (payload) => {
  document.querySelector("#probe").textContent = JSON.stringify(payload);
});
socket.connect();
channel.join()
  .receive("ok", () => {
    const name = window.name;
    const windowID = name && new TextEncoder().encode(name).length <= 64
      ? name
      : crypto.randomUUID();
    window.name = windowID;
    status.dataset.windowId = windowID;
    status.textContent = `Joined ${channel.topic}`;
    channel.push("window-initialized", {
      window_id: windowID,
      socket_id: socketID,
    }).receive("error", ({ reason }) => {
      status.textContent = `Window initialization rejected: ${reason}`;
    });
  })
  .receive("error", ({ reason }) => {
    status.textContent = `Join rejected: ${reason}`;
  })
  .receive("timeout", () => {
    status.textContent = "Join timed out";
  });
