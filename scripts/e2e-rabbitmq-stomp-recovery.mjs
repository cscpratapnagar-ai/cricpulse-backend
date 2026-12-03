#!/usr/bin/env node
import fs from "node:fs";

const wsA = process.env.WS_URL_A;
const wsB = process.env.WS_URL_B;
const apiA = process.env.API_BASE_URL_A;
const apiB = process.env.API_BASE_URL_B;
const inningsId = process.env.INNINGS_ID;
const readyFile = process.env.WS_READY_FILE;
const doneFile = process.env.WS_DONE_FILE;
const outputFile = process.env.WS_OUTPUT_FILE;
if (![wsA, wsB, apiA, apiB, inningsId, readyFile, doneFile, outputFile].every(Boolean)) {
  throw new Error("Both WebSocket URLs, both API URLs, innings ID and monitor files are required");
}
if (typeof WebSocket === "undefined") throw new Error("Node.js 22+ built-in WebSocket is required");

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

function parseFrame(raw) {
  const normalized = raw.replace(/\r\n/g, "\n");
  const separator = normalized.indexOf("\n\n");
  if (separator < 0) return null;
  const lines = normalized.slice(0, separator).split("\n");
  const command = lines.shift()?.trim();
  const headers = Object.fromEntries(lines.filter(Boolean).map(line => {
    const index = line.indexOf(":");
    return [line.slice(0, index), line.slice(index + 1)];
  }));
  return { command, headers, body: normalized.slice(separator + 2) };
}

function createViewer(url, label) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(url);
    const messages = [];
    let buffer = "";
    let connected = false;
    let subscribed = false;
    let settled = false;
    const timeout = setTimeout(() => {
      if (!settled) {
        settled = true;
        socket.close();
        reject(new Error(`${label} STOMP CONNECT/SUBSCRIBE timed out`));
      }
    }, 15000);
    const send = (command, headers = {}) => {
      const headerText = Object.entries(headers).map(([key, value]) => `${key}:${value}`).join("\n");
      socket.send(`${command}\n${headerText}\n\n\0`);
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
          const raw = buffer.slice(0, end);
          buffer = buffer.slice(end + 1);
          const frame = parseFrame(raw);
          if (!frame) continue;
          if (frame.command === "CONNECTED" && !connected) {
            connected = true;
            send("SUBSCRIBE", {
              id: `rabbit-restart-${label}`,
              destination: `/topic/public/innings/${inningsId}`,
              ack: "auto"
            });
            // Spring SimpleBroker has no SUBSCRIBE receipt; allow the broker to
            // process the subscription before the scoring command is issued.
            setTimeout(() => {
              if (settled) return;
              subscribed = true;
              settled = true;
              clearTimeout(timeout);
              resolve({ socket, messages, label });
            }, 350);
          } else if (frame.command === "MESSAGE") {
            let payload;
            try { payload = JSON.parse(frame.body); }
            catch { throw new Error(`${label} received a non-JSON STOMP MESSAGE`); }
            messages.push(payload);
          } else if (frame.command === "ERROR") {
            throw new Error(`${label} STOMP ERROR: ${frame.body}`);
          }
        }
      } catch (error) {
        clearTimeout(timeout);
        if (!settled) {
          settled = true;
          reject(error);
        }
        socket.close();
      }
    });
    socket.addEventListener("error", () => {
      clearTimeout(timeout);
      if (!settled) {
        settled = true;
        reject(new Error(`${label} WebSocket transport error`));
      }
    });
    socket.addEventListener("close", event => {
      if (!settled) {
        settled = true;
        clearTimeout(timeout);
        reject(new Error(`${label} closed before subscribing (code=${event.code})`));
      }
    });
  });
}

async function snapshot(apiBase) {
  const response = await fetch(`${apiBase}/public/innings/${inningsId}`);
  if (!response.ok) throw new Error(`REST snapshot ${apiBase} failed HTTP ${response.status}`);
  const body = await response.json();
  const version = Number(body.eventVersion);
  if (!Number.isSafeInteger(version)) throw new Error(`REST snapshot ${apiBase} has no integer eventVersion`);
  return {
    eventVersion: version,
    runs: Number(body.runs),
    wickets: Number(body.wickets),
    legalBalls: Number(body.legalBalls)
  };
}

let viewerA;
let viewerB;
try {
  [viewerA, viewerB] = await Promise.all([
    createViewer(wsA, "replica-a"),
    createViewer(wsB, "replica-b")
  ]);
  fs.writeFileSync(readyFile, "both-viewers-subscribed");
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline && !fs.existsSync(doneFile)) await sleep(50);
  if (!fs.existsSync(doneFile)) throw new Error("Timed out waiting for the post-subscription scoring command");

  const eventDeadline = Date.now() + 15000;
  while (Date.now() < eventDeadline && (viewerA.messages.length < 1 || viewerB.messages.length < 1)) await sleep(50);
  await sleep(1200);

  if (viewerA.messages.length !== 1 || viewerB.messages.length !== 1) {
    throw new Error(`Expected exactly one post-restart event per viewer; replica A=${viewerA.messages.length}, replica B=${viewerB.messages.length}`);
  }
  const eventA = viewerA.messages[0];
  const eventB = viewerB.messages[0];
  const fields = ["eventId", "eventVersion", "inningsId", "runs", "wickets", "legalBalls"];
  for (const field of fields) {
    if (String(eventA[field]) !== String(eventB[field])) {
      throw new Error(`Cross-replica STOMP parity failed for ${field}: A=${eventA[field]} B=${eventB[field]}`);
    }
  }
  if (!eventA.eventId || eventA.inningsId !== inningsId || !Number.isSafeInteger(Number(eventA.eventVersion))) {
    throw new Error("Post-restart STOMP event is missing its event ID, innings ID or numeric version");
  }
  if (Number(eventA.runs) !== 2 || Number(eventA.wickets) !== 0 || Number(eventA.legalBalls) !== 1) {
    throw new Error(`Unexpected post-restart score projection: ${JSON.stringify(eventA)}`);
  }

  const [restA, restB] = await Promise.all([snapshot(apiA), snapshot(apiB)]);
  for (const field of ["eventVersion", "runs", "wickets", "legalBalls"]) {
    if (restA[field] !== restB[field] || restA[field] !== Number(eventA[field === "eventVersion" ? "eventVersion" : field])) {
      throw new Error(`REST/STOMP snapshot mismatch for ${field}: REST-A=${restA[field]} REST-B=${restB[field]} STOMP=${eventA[field]}`);
    }
  }

  const result = {
    ok: true,
    crossReplicaEventParity: true,
    exactlyOnePostRestartEventPerViewer: true,
    restSnapshotsAgree: true,
    eventId: eventA.eventId,
    eventVersion: Number(eventA.eventVersion),
    score: { runs: Number(eventA.runs), wickets: Number(eventA.wickets), legalBalls: Number(eventA.legalBalls) },
    replicaAEvents: viewerA.messages.length,
    replicaBEvents: viewerB.messages.length,
    restReplicaA: restA,
    restReplicaB: restB
  };
  fs.writeFileSync(outputFile, JSON.stringify(result, null, 2));
  console.log(JSON.stringify(result, null, 2));
} catch (error) {
  const result = { ok: false, error: error.message, replicaAEvents: viewerA?.messages?.length ?? 0, replicaBEvents: viewerB?.messages?.length ?? 0 };
  fs.writeFileSync(outputFile, JSON.stringify(result, null, 2));
  console.error(`FAIL: ${error.message}`);
  process.exitCode = 1;
} finally {
  viewerA?.socket.close();
  viewerB?.socket.close();
}
