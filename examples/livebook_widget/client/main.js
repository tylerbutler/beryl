import { getChannel, transportDecode, transportEncode } from "./upstream/hooks/js_view/channel.js";

const ref = "fixture-ref";
const id = "download-widget";
const channel = getChannel("fixture-session");
const status = document.querySelector("#status");
const download = document.querySelector("#download");
const leave = document.querySelector("#leave");
let filename;

channel.on(`init:${ref}:${id}`, (raw) => {
  const [[ok], data] = transportDecode(raw);
  if (!ok) {
    status.textContent = "Widget unavailable";
    return;
  }
  filename = data.filename;
  download.textContent = data.label;
  download.disabled = false;
  status.textContent = "Widget ready";
});

channel.on(`event:${ref}`, (raw) => {
  const [[event], data] = transportDecode(raw);
  if (event === "unavailable") {
    download.disabled = true;
    status.textContent = "Widget unavailable";
    return;
  }
  const [info, bytes] = data;
  if (event !== "download_content" || !(bytes instanceof ArrayBuffer) || Object.keys(info).length !== 0) {
    throw new Error("Expected an annotated binary download");
  }
  const url = URL.createObjectURL(new Blob([bytes], { type: "application/octet-stream" }));
  const link = document.createElement("a");
  link.href = url;
  link.download = filename;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 0);
});

channel.joinPush
  .receive("ok", () => {
    leave.disabled = false;
    channel.push("connect", { connect_token: "fixture-connect", ref, id });
  })
  .receive("error", ({ reason }) => { status.textContent = reason; });

download.addEventListener("click", () => {
  channel.push("event", transportEncode(["download", ref], {}));
});

leave.addEventListener("click", () => {
  channel.leave().receive("ok", () => {
    download.disabled = true;
    leave.disabled = true;
    status.textContent = "Channel left";
  });
});
