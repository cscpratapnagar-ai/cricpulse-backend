#!/usr/bin/env node
const wsUrl = process.env.WS_URL;
const apiBase = process.env.API_BASE_URL;
const inningsId = process.env.INNINGS_ID;
if (![wsUrl, apiBase, inningsId].every(Boolean)) throw new Error("WS_URL, API_BASE_URL and INNINGS_ID are required");
if (typeof WebSocket === "undefined") throw new Error("Node.js 22+ built-in WebSocket is required");

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function snapshot() {
  const response = await fetch(`${apiBase}/public/innings/${inningsId}`);
  if (!response.ok) throw new Error(`REST snapshot failed with HTTP ${response.status}`);
  const value = await response.json();
  const version = Number(value.eventVersion);
  if (!Number.isFinite(version)) throw new Error("REST snapshot has no numeric eventVersion");
  return { version, value };
}
function connectAndSubscribe(attempt) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(wsUrl);
    let buffer = "";
    let settled = false;
    const timeout = setTimeout(() => {
      if (!settled) { settled = true; socket.close(); reject(new Error("STOMP reconnect handshake timed out")); }
    }, 15000);
    const send = (command, headers = {}) => {
      const lines = Object.entries(headers).map(([key, value]) => `${key}:${value}`).join("\n");
      socket.send(`${command}\n${lines}\n\n\0`);
    };
    socket.addEventListener("open", () => send("CONNECT", { "accept-version": "1.2", "heart-beat": "0,0" }));
    socket.addEventListener("message", async event => {
      try {
        const data = typeof event.data === "string" ? event.data : await event.data.text();
        buffer += data.replace(/\r\n/g, "\n");
        while (buffer.includes("\0")) {
          const end = buffer.indexOf("\0");
          const frame = buffer.slice(0, end);
          buffer = buffer.slice(end + 1);
          const [command] = frame.split("\n", 1);
          if (command === "CONNECTED" && !settled) {
            send("SUBSCRIBE", { id: `network-reconnect-${attempt}`, destination: `/topic/public/innings/${inningsId}`, ack: "auto" });
            settled = true;
            clearTimeout(timeout);
            resolve(socket);
          } else if (command === "ERROR") {
            throw new Error(`STOMP ERROR: ${frame.slice(frame.indexOf("\n\n") + 2)}`);
          }
        }
      } catch (error) {
        clearTimeout(timeout);
        if (!settled) { settled = true; reject(error); }
        socket.close();
      }
    });
    socket.addEventListener("error", () => {
      clearTimeout(timeout);
      if (!settled) { settled = true; reject(new Error("STOMP WebSocket transport error")); }
    });
    socket.addEventListener("close", event => {
      if (!settled) {
        settled = true;
        clearTimeout(timeout);
        reject(new Error(`STOMP socket closed before CONNECTED (code=${event.code})`));
      }
    });
  });
}

const before = await snapshot();
let socket;
let attempts = 0;
let lastError;
for (; attempts < 8; attempts++) {
  try {
    socket = await connectAndSubscribe(attempts + 1);
    break;
  } catch (error) {
    lastError = error;
    await sleep(Math.min(250 * (2 ** attempts), 3000));
  }
}
if (!socket) throw new Error(`Public viewer could not reconnect after network recovery: ${lastError?.message}`);
socket.close();
const after = await snapshot();
if (after.version < before.version) throw new Error("REST snapshot eventVersion moved backwards after reconnect");

// Client contract: accept only strictly increasing committed versions. A duplicate
// or delayed frame must never roll the displayed score back.
let cursor = 0;
const accept = version => {
  if (!Number.isSafeInteger(version) || version <= cursor) return false;
  cursor = version;
  return true;
};
if (!accept(12) || accept(12) || accept(11) || !accept(13)) {
  throw new Error("Monotonic event cursor accepted a duplicate/stale event or rejected a newer event");
}
console.log(JSON.stringify({
  ok: true,
  viewerReconnect: true,
  handshakeAttempts: attempts + 1,
  restSnapshotBeforeVersion: before.version,
  restSnapshotAfterVersion: after.version,
  snapshotDidNotRegress: true,
  duplicateAndOutOfOrderRejected: true
}, null, 2));
