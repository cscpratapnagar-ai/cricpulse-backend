#!/usr/bin/env node
import fs from "node:fs";

const wsA = process.env.WS_URL_A;
const wsB = process.env.WS_URL_B;
const apiA = process.env.API_BASE_URL_A;
const apiB = process.env.API_BASE_URL_B;
const inningsId = process.env.INNINGS_ID;
const files = {
  ready: process.env.WS_READY_FILE,
  disconnected: process.env.WS_DISCONNECTED_FILE,
  allowReconnect: process.env.WS_ALLOW_RECONNECT_FILE,
  recovered: process.env.WS_RECOVERED_FILE,
  done: process.env.WS_DONE_FILE,
  output: process.env.WS_OUTPUT_FILE
};
if (![wsA, wsB, apiA, apiB, inningsId, ...Object.values(files)].every(Boolean)) {
  throw new Error("Both viewers, API URLs, innings ID and all monitor files are required");
}
if (typeof WebSocket === "undefined") throw new Error("Node.js 22+ built-in WebSocket is required");

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const waitForFile = async (path, timeoutMs, description) => {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (fs.existsSync(path)) return;
    await sleep(50);
  }
  throw new Error(`Timed out waiting for ${description}`);
};

function parseFrame(raw) {
  const normalized = raw.replace(/\r\n/g, "\n");
  const separator = normalized.indexOf("\n\n");
  if (separator < 0) return null;
  const lines = normalized.slice(0, separator).split("\n");
  const command = lines.shift()?.trim();
  return { command, body: normalized.slice(separator + 2) };
}

function connectAndSubscribe(url, label, messages, attempt) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(url);
    let buffer = "";
    let settled = false;
    let connected = false;
    let resolveClosed;
    const closed = new Promise(done => { resolveClosed = done; });
    const timeout = setTimeout(() => {
      if (!settled) {
        settled = true;
        socket.close();
        reject(new Error(`${label} STOMP handshake timed out (attempt ${attempt})`));
      }
    }, 10000);
    const send = (command, headers = {}) => {
      const lines = Object.entries(headers).map(([key, value]) => `${key}:${value}`).join("\n");
      socket.send(`${command}\n${lines}\n\n\0`);
    };
    socket.addEventListener("open", () => send("CONNECT", {
      "accept-version": "1.2",
      "heart-beat": "0,0"
    }));
    socket.addEventListener("message", async event => {
      try {
        const data = typeof event.data === "string" ? event.data : await event.data.text();
        buffer += data.replace(/\r\n/g, "\n");
        while (buffer.includes("\0")) {
          const end = buffer.indexOf("\0");
          const frame = parseFrame(buffer.slice(0, end));
          buffer = buffer.slice(end + 1);
          if (!frame) continue;
          if (frame.command === "CONNECTED" && !connected) {
            connected = true;
            send("SUBSCRIBE", {
              id: `rabbit-restart-${label}-${attempt}`,
              destination: `/topic/public/innings/${inningsId}`,
              ack: "auto"
            });
            setTimeout(() => {
              if (settled) return;
              if (socket.readyState !== WebSocket.OPEN) {
                settled = true;
                clearTimeout(timeout);
                reject(new Error(`${label} closed before subscription settled`));
                return;
              }
              settled = true;
              clearTimeout(timeout);
              resolve({ socket, messages, closed, label });
            }, 400);
          } else if (frame.command === "MESSAGE") {
            try { messages.push(JSON.parse(frame.body)); }
            catch { throw new Error(`${label} received a non-JSON STOMP MESSAGE`); }
          } else if (frame.command === "ERROR") {
            throw new Error(`${label} STOMP ERROR: ${frame.body}`);
          }
        }
      } catch (error) {
        if (!settled) {
          settled = true;
          clearTimeout(timeout);
          reject(error);
        }
        socket.close();
      }
    });
    socket.addEventListener("error", () => {
      if (!settled) {
        settled = true;
        clearTimeout(timeout);
        reject(new Error(`${label} WebSocket transport error`));
      }
    });
    socket.addEventListener("close", event => {
      resolveClosed({ code: event.code, reason: event.reason });
      if (!settled) {
        settled = true;
        clearTimeout(timeout);
        reject(new Error(`${label} closed before CONNECTED (code=${event.code})`));
      }
    });
  });
}

async function reconnect(url, label, messages) {
  const deadline = Date.now() + 150000;
  let attempt = 0;
  let lastError;
  while (Date.now() < deadline) {
    attempt += 1;
    try {
      const session = await connectAndSubscribe(url, label, messages, attempt);
      if (session.socket.readyState === WebSocket.OPEN) return { ...session, reconnectAttempts: attempt };
      session.socket.close();
      lastError = new Error("socket closed immediately after subscription");
    } catch (error) {
      lastError = error;
    }
    await sleep(Math.min(500 + attempt * 250, 2500));
  }
  throw new Error(`${label} failed to reconnect/resubscribe: ${lastError?.message ?? "timeout"}`);
}

async function waitForClose(session, label) {
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      reject(new Error(`${label} viewer did not disconnect during RabbitMQ restart`));
    }, 45000);
    session.closed.then(
      result => {
        clearTimeout(timeout);
        resolve(result);
      },
      error => {
        clearTimeout(timeout);
        reject(error);
      }
    );
  });
}

async function snapshot(apiBase) {
  const response = await fetch(`${apiBase}/public/innings/${inningsId}`);
  if (!response.ok) throw new Error(`REST snapshot ${apiBase} failed HTTP ${response.status}`);
  const body = await response.json();
  const version = Number(body.eventVersion);
  if (!Number.isSafeInteger(version)) throw new Error(`REST snapshot ${apiBase} has no integer eventVersion`);
  return { eventVersion: version, runs: Number(body.runs), wickets: Number(body.wickets), legalBalls: Number(body.legalBalls) };
}

let sessions = [];
let messagesA = [];
let messagesB = [];
try {
  const [initialA, initialB] = await Promise.all([
    connectAndSubscribe(wsA, "replica-a", messagesA, 1),
    connectAndSubscribe(wsB, "replica-b", messagesB, 1)
  ]);
  sessions = [initialA, initialB];
  fs.writeFileSync(files.ready, "both-viewers-connected-and-subscribed");
  await Promise.all([
    waitForClose(initialA, "replica-a"),
    waitForClose(initialB, "replica-b")
  ]);
  fs.writeFileSync(files.disconnected, "both-original-viewer-sockets-disconnected");

  await waitForFile(files.allowReconnect, 180000, "both RabbitMQ relays to recover");
  const [recoveredA, recoveredB] = await Promise.all([
    reconnect(wsA, "replica-a", messagesA),
    reconnect(wsB, "replica-b", messagesB)
  ]);
  sessions = [recoveredA, recoveredB];
  fs.writeFileSync(files.recovered, "both-original-viewers-reconnected-and-resubscribed");

  await waitForFile(files.done, 30000, "the post-reconnect scoring command");
  const eventDeadline = Date.now() + 20000;
  while (Date.now() < eventDeadline && (messagesA.length < 1 || messagesB.length < 1)) await sleep(50);
  await sleep(1000);
  if (messagesA.length !== 1 || messagesB.length !== 1) {
    throw new Error(`Expected exactly one post-reconnect event per viewer; A=${messagesA.length}, B=${messagesB.length}`);
  }
  const eventA = messagesA[0], eventB = messagesB[0];
  for (const field of ["eventId", "eventVersion", "inningsId", "runs", "wickets", "legalBalls"]) {
    if (String(eventA[field]) !== String(eventB[field])) {
      throw new Error(`Cross-replica STOMP parity failed for ${field}: A=${eventA[field]} B=${eventB[field]}`);
    }
  }
  if (!eventA.eventId || eventA.inningsId !== inningsId || !Number.isSafeInteger(Number(eventA.eventVersion))) {
    throw new Error("Recovered STOMP event is missing eventId, inningsId or numeric eventVersion");
  }
  if (Number(eventA.runs) !== 2 || Number(eventA.wickets) !== 0 || Number(eventA.legalBalls) !== 1) {
    throw new Error(`Unexpected recovered score projection: ${JSON.stringify(eventA)}`);
  }
  const [restA, restB] = await Promise.all([snapshot(apiA), snapshot(apiB)]);
  for (const field of ["eventVersion", "runs", "wickets", "legalBalls"]) {
    if (restA[field] !== restB[field] || restA[field] !== Number(eventA[field])) {
      throw new Error(`REST/STOMP mismatch for ${field}: A=${restA[field]} B=${restB[field]} STOMP=${eventA[field]}`);
    }
  }
  const result = {
    ok: true,
    originalViewerSocketsDisconnectedDuringBrokerRestart: true,
    originalViewersReconnectedAndResubscribed: true,
    reconnectAttempts: { replicaA: recoveredA.reconnectAttempts, replicaB: recoveredB.reconnectAttempts },
    exactlyOnePostReconnectEventPerViewer: true,
    crossReplicaEventParity: true,
    restSnapshotsAgree: true,
    eventId: eventA.eventId,
    eventVersion: Number(eventA.eventVersion),
    score: { runs: Number(eventA.runs), wickets: Number(eventA.wickets), legalBalls: Number(eventA.legalBalls) },
    restReplicaA: restA,
    restReplicaB: restB
  };
  fs.writeFileSync(files.output, JSON.stringify(result, null, 2));
  console.log(JSON.stringify(result, null, 2));
} catch (error) {
  const result = {
    ok: false,
    error: error.message,
    replicaAEvents: messagesA.length,
    replicaBEvents: messagesB.length
  };
  fs.writeFileSync(files.output, JSON.stringify(result, null, 2));
  console.error(`FAIL: ${error.message}`);
  process.exitCode = 1;
} finally {
  for (const session of sessions) session.socket.close();
}
