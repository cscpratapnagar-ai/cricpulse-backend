#!/usr/bin/env node
import fs from "node:fs";

const wsUrl = process.env.WS_URL;
const inningsId = process.env.INNINGS_ID;
const baseUrl = process.env.BASE_URL;
const privateTokenA = process.env.PRIVATE_TOKEN_A;
const privateTokenB = process.env.PRIVATE_TOKEN_B;
const readyFile = process.env.WS_READY_FILE;
const doneFile = process.env.WS_DONE_FILE;
const outputFile = process.env.WS_OUTPUT_FILE;
if (![wsUrl, inningsId, baseUrl, privateTokenA, privateTokenB, readyFile, doneFile, outputFile].every(Boolean)) {
  throw new Error("Replica B WebSocket URL, innings, REST URL, two private viewer tokens and output paths are required");
}
if (typeof WebSocket === "undefined") throw new Error("Node.js 22+ built-in WebSocket is required");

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
function sendFrame(socket, command, headers = {}) {
  const headerText = Object.entries(headers).map(([key, value]) => `${key}:${value}`).join("\n");
  socket.send(`${command}\n${headerText}\n\n\0`);
}
function connect(destination, token, onPayload) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(wsUrl);
    let buffer = "";
    let subscribed = false;
    const timeout = setTimeout(() => {
      socket.close();
      reject(new Error(`Timed out subscribing to ${destination} through replica B`));
    }, 15000);
    socket.addEventListener("open", () => sendFrame(socket, "CONNECT", {
      "accept-version": "1.2",
      "heart-beat": "0,0",
      ...(token ? { Authorization: `Bearer ${token}` } : {})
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
          if (frame.command === "CONNECTED" && !subscribed) {
            sendFrame(socket, "SUBSCRIBE", { id: `replica-b-${Math.random()}`, destination, ack: "auto" });
            subscribed = true;
            clearTimeout(timeout);
            setTimeout(() => resolve(socket), 300);
          } else if (frame.command === "MESSAGE") {
            onPayload(JSON.parse(frame.body));
          } else if (frame.command === "ERROR") {
            throw new Error(`STOMP broker ERROR: ${frame.body}`);
          }
        }
      } catch (error) {
        clearTimeout(timeout);
        socket.close();
        reject(error);
      }
    });
    socket.addEventListener("error", () => {
      clearTimeout(timeout);
      reject(new Error(`STOMP transport failed for ${destination}`));
    });
  });
}

const streams = { public: [], privateA: [], privateB: [] };
const sockets = [];
let failure;
try {
  const eventReady = new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("Timed out waiting for both pre- and post-failover committed deliveries")), 30000);
    globalThis.resolveFailoverEvents = () => {
      if (Object.values(streams).every(events => events.length >= 2)) {
        clearTimeout(timeout);
        resolve();
      }
    };
  });
  sockets.push(await connect(`/topic/public/innings/${inningsId}`, null, value => {
    streams.public.push(value);
    globalThis.resolveFailoverEvents?.();
  }));
  sockets.push(await connect(`/topic/innings/${inningsId}`, privateTokenA, value => {
    streams.privateA.push(value);
    globalThis.resolveFailoverEvents?.();
  }));
  sockets.push(await connect(`/topic/innings/${inningsId}`, privateTokenB, value => {
    streams.privateB.push(value);
    globalThis.resolveFailoverEvents?.();
  }));
  fs.writeFileSync(readyFile, "replica-b-public-and-private-viewers-subscribed");
  await eventReady;

  const expected = streams.public;
  const versions = expected.map(event => Number(event.eventVersion));
  if (expected.length !== 2 || expected.some((event, index) =>
    !event.eventId || Number(event.runs) !== (index === 0 ? 2 : 3) || Number(event.wickets) !== 0 || Number(event.legalBalls) !== index + 1
  ) || new Set(expected.map(event => event.eventId)).size !== 2 ||
      versions.some(value => !Number.isFinite(value)) || versions[1] <= versions[0]) {
    throw new Error("Public replica-B stream did not contain exactly two unique, ordered pre/post-failover score snapshots");
  }
  for (const [label, events] of Object.entries({ privateA: streams.privateA, privateB: streams.privateB })) {
    if (events.length !== 2 || events.some((event, index) =>
      event.eventId !== expected[index].eventId || Number(event.eventVersion) !== versions[index] ||
      Number(event.runs) !== Number(expected[index].runs) || Number(event.legalBalls) !== Number(expected[index].legalBalls)
    )) {
      throw new Error(`${label} did not receive identical pre/post-failover event IDs, versions and score snapshots`);
    }
  }

  const response = await fetch(`${baseUrl}/public/innings/${inningsId}`);
  if (!response.ok) throw new Error(`Replica-B REST recovery failed with HTTP ${response.status}`);
  const recovered = await response.json();
  if (Number(recovered.eventVersion) !== versions[1] || Number(recovered.runs) !== 3 ||
      Number(recovered.wickets) !== 0 || Number(recovered.legalBalls) !== 2) {
    throw new Error("Replica-B REST snapshot does not match the latest post-failover STOMP event");
  }
  fs.writeFileSync(outputFile, JSON.stringify({
    ok: true,
    crossReplicaFailover: true,
    eventIds: expected.map(event => event.eventId),
    eventVersions: versions,
    privateTopicParity: true,
    authenticatedPrivateViewers: 2,
    recoveredEventVersion: Number(recovered.eventVersion),
    latestEventVersion: versions[1],
    recoveredSnapshotMatches: true
  }, null, 2));
  console.log("PASS: replica B delivered the first event published by replica A and continued delivery after replica A shutdown");
  console.log("PASS: public and both authenticated private viewers received identical ordered events; REST snapshot matches latest version");
} catch (error) {
  failure = error;
  for (const socket of sockets) socket.close();
  fs.writeFileSync(outputFile, JSON.stringify({ ok: false, error: error.message, streams }, null, 2));
  console.error(`FAIL: ${error.message}`);
  process.exitCode = 1;
} finally {
  for (const socket of sockets) socket.close();
  fs.writeFileSync(doneFile, failure ? "failed" : "done");
}
