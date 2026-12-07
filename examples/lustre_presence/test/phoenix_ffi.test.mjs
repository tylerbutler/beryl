import assert from "node:assert/strict";
import test from "node:test";
import {
  channel,
  newSocket,
  onChannelClose,
  onChannelError,
  onClose,
  onError,
  onMessage,
  onPageHide,
  unsubscribe,
} from "../client/src/lustre_presence_client/phoenix_ffi.mjs";

for (const [event, register, deliver, nativeArity] of [
  ["close", onClose, (socket) => socket.onConnClose(new Event("close")), 1],
  ["error", onError, (socket) => socket.onConnError(new Event("error")), 3],
]) {
  test(`socket ${event} callbacks receive no arguments and unsubscribe individually`, () => {
    const socket = newSocket("/socket");
    socket.closeWasClean = true;
    const calls = [];
    const remainingCalls = [];
    const nativeCalls = [];
    const nativeRegister = event === "close" ? "onClose" : "onError";
    socket[nativeRegister]((...args) => nativeCalls.push(args));
    const subscription = register(socket, (...args) => calls.push(args));
    register(socket, (...args) => remainingCalls.push(args));

    deliver(socket);
    unsubscribe(subscription);
    deliver(socket);

    assert.deepEqual(calls, [[]]);
    assert.deepEqual(remainingCalls, [[], []]);
    assert.deepEqual(
      nativeCalls.map((args) => args.length),
      [nativeArity, nativeArity],
    );
  });
}

for (const [event, register, nativeArity] of [
  ["phx_close", onChannelClose, 3],
  ["phx_error", onChannelError, 1],
]) {
  test(`channel ${event} callbacks receive no arguments and unsubscribe individually`, () => {
    const socket = newSocket("/socket");
    const topic = channel(socket, "page:dashboard", {});
    const calls = [];
    const remainingCalls = [];
    const nativeCalls = [];
    if (event === "phx_close") {
      topic.on(event, (...args) => nativeCalls.push(args));
    } else {
      topic.onError((...args) => nativeCalls.push(args));
    }
    const subscription = register(topic, (...args) => calls.push(args));
    register(topic, (...args) => remainingCalls.push(args));

    topic.trigger(event, { reason: "test" }, "ref", "join_ref");
    unsubscribe(subscription);
    topic.trigger(event, { reason: "test" }, "ref", "join_ref");

    assert.deepEqual(calls, [[]]);
    assert.deepEqual(remainingCalls, [[], []]);
    assert.deepEqual(
      nativeCalls.map((args) => args.length),
      [nativeArity, nativeArity],
    );
  });
}

test("unsubscribe removes only its channel callback", () => {
  const socket = newSocket("/socket");
  const topic = channel(socket, "page:dashboard", {});
  let firstCalls = 0;
  let secondCalls = 0;

  const first = onMessage(topic, "presence_diff", () => {
    firstCalls += 1;
  });
  onMessage(topic, "presence_diff", () => {
    secondCalls += 1;
  });

  topic.trigger("presence_diff", {});
  unsubscribe(first);
  topic.trigger("presence_diff", {});

  assert.equal(firstCalls, 1);
  assert.equal(secondCalls, 2);
});

test("unsubscribe removes the page cleanup callback", () => {
  const target = new EventTarget();
  const addEventListener = globalThis.addEventListener;
  const removeEventListener = globalThis.removeEventListener;
  globalThis.addEventListener = target.addEventListener.bind(target);
  globalThis.removeEventListener = target.removeEventListener.bind(target);

  try {
    let calls = 0;
    const subscription = onPageHide(() => {
      calls += 1;
    });

    target.dispatchEvent(new Event("pagehide"));
    unsubscribe(subscription);
    target.dispatchEvent(new Event("pagehide"));

    assert.equal(calls, 1);
  } finally {
    globalThis.addEventListener = addEventListener;
    globalThis.removeEventListener = removeEventListener;
  }
});
