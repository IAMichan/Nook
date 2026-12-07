import assert from "node:assert/strict";
import test from "node:test";
import {
  GENERIC_ALERT,
  MAX_BODY,
  PUSH_LIMITS,
  admit,
  apnsJWT,
  apnsPayload,
  handlePush,
  parsePushRequest,
  pushConfigured,
  sha256Hex,
} from "../worker/push.js";

const room = "cae98fe2b67a6f65273aa18446bdf884";
const token = "a1".repeat(32);
const sealed = { d: "0123456789abcdef", s: "A".repeat(120) };

async function makeEnv() {
  const pair = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const der = Buffer.from(await crypto.subtle.exportKey("pkcs8", pair.privateKey)).toString("base64");
  const pem = `-----BEGIN PRIVATE KEY-----\n${der.match(/.{1,64}/g).join("\n")}\n-----END PRIVATE KEY-----`;
  return { env: { APNS_KEY: pem, APNS_KEY_ID: "ABCDE12345", APNS_TEAM_ID: "TEAM123456" }, publicKey: pair.publicKey };
}

function request(body, { method = "POST" } = {}) {
  const text = typeof body === "string" ? body : JSON.stringify(body);
  return new Request("https://relay.example/v1/push", { method, body: method === "POST" ? text : undefined });
}

function deps({ status = 200, reason, limit = async () => true, fail = false } = {}) {
  const sent = [];
  return {
    sent,
    cache: {},
    now: () => 1_760_000_000,
    limit,
    fetch: async (url, init) => {
      if (fail) throw new Error("offline");
      sent.push({ url, init });
      return new Response(reason ? JSON.stringify({ reason }) : null, { status });
    },
  };
}

function fromBase64url(text) {
  return Buffer.from(text.replace(/-/g, "+").replace(/_/g, "/"), "base64");
}

test("checks every field and refuses the rest", () => {
  const ok = parsePushRequest({ room, token: token.toUpperCase(), production: true, sealed, collapse: "ab12", urgent: true });
  assert.equal(ok.value.token, token, "lowercased for the URL");
  assert.equal(ok.value.urgent, true);
  assert.equal(parsePushRequest({ room, token, production: false, sealed }).value.urgent, false);

  const bad = [
    null,
    [],
    { room: "../x", token, production: true, sealed },
    { room, token: "zz".repeat(32), production: true, sealed },
    { room, token: "ab", production: true, sealed },
    { room, token: `${token}/../x`, production: true, sealed },
    { room, token, production: "yes", sealed },
    { room, token, production: true },
    { room, token, production: true, sealed: { d: "not hex", s: sealed.s } },
    { room, token, production: true, sealed: { d: sealed.d, s: "short" } },
    { room, token, production: true, sealed: { d: sealed.d, s: "A".repeat(3001) } },
    { room, token, production: true, sealed: { d: sealed.d, s: "<script>".repeat(10) } },
    { room, token, production: true, sealed, collapse: "approval:session:item" },
    { room, token, production: true, sealed, urgent: 1 },
  ];
  for (const body of bad) assert.ok(parsePushRequest(body).error, JSON.stringify(body));
});

test("the alert Apple sees is generic, mutable and carries the blob untouched", () => {
  const payload = apnsPayload({ sealed, urgent: false });
  assert.deepEqual(payload.aps.alert, GENERIC_ALERT);
  assert.equal(payload.aps["mutable-content"], 1);
  assert.equal(payload.aps["interruption-level"], "active");
  assert.deepEqual(payload["nook-sealed"], sealed);
  assert.equal(apnsPayload({ sealed, urgent: true }).aps["interruption-level"], "time-sensitive");
  assert.ok(!JSON.stringify(payload).includes(room), "no room in what Apple gets");
});

test("limits per minute and per hour", () => {
  const limits = { perMinute: 2, perHour: 3 };
  let state;
  const at = (now) => {
    const result = admit(state, now, limits);
    state = result.state;
    return result.allowed;
  };
  assert.deepEqual([at(0), at(1), at(2)], [true, true, false], "two a minute");
  assert.deepEqual([at(60), at(61)], [true, false], "the hour's third, then the hour is full");
  assert.equal(at(3600), true, "a new hour");
  assert.ok(PUSH_LIMITS.room.perMinute > 0 && PUSH_LIMITS.token.perHour >= PUSH_LIMITS.room.perHour);
});

test("signs an ES256 token Apple can check, and reuses it", async () => {
  const { env, publicKey } = await makeEnv();
  const cache = {};
  const jwt = await apnsJWT(env, 1000, cache);
  const [header, claims, signature] = jwt.split(".");
  assert.deepEqual(JSON.parse(fromBase64url(header)), { alg: "ES256", kid: "ABCDE12345" });
  assert.deepEqual(JSON.parse(fromBase64url(claims)), { iss: "TEAM123456", iat: 1000 });
  const valid = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, fromBase64url(signature),
    new TextEncoder().encode(`${header}.${claims}`));
  assert.ok(valid);
  assert.equal(await apnsJWT(env, 1000 + 49 * 60, cache), jwt, "reused within 50 minutes");
  assert.notEqual(await apnsJWT(env, 1000 + 51 * 60, cache), jwt, "a new one after");
});

test("is off without Nook's APNs key", async () => {
  assert.equal(pushConfigured({}), false);
  const response = await handlePush(request({ room, token, production: true, sealed }), {}, deps());
  assert.equal(response.status, 501);
});

test("forwards a valid push to the right APNs host with the right headers", async () => {
  const { env } = await makeEnv();
  const d = deps();
  const response = await handlePush(request({ room, token, production: false, sealed, collapse: "ab12", urgent: true }), env, d);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { apns: 200 });
  assert.equal(d.sent.length, 1);
  const { url, init } = d.sent[0];
  assert.equal(url, `https://api.sandbox.push.apple.com/3/device/${token}`);
  assert.equal(init.headers["apns-topic"], "nl.imdigital.nook.companion");
  assert.equal(init.headers["apns-push-type"], "alert");
  assert.equal(init.headers["apns-priority"], "10");
  assert.equal(init.headers["apns-collapse-id"], "ab12");
  assert.match(init.headers.authorization, /^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
  assert.deepEqual(JSON.parse(init.body)["nook-sealed"], sealed);

  const production = deps();
  await handlePush(request({ room, token, production: true, sealed }), { ...env, APNS_TOPIC: "com.example.app" }, production);
  assert.equal(production.sent[0].url, `https://api.push.apple.com/3/device/${token}`);
  assert.equal(production.sent[0].init.headers["apns-topic"], "com.example.app");
  assert.equal(production.sent[0].init.headers["apns-priority"], "5");
  assert.equal(production.sent[0].init.headers["apns-collapse-id"], undefined);
});

test("passes Apple's answer back so the Mac can drop a dead token", async () => {
  const { env } = await makeEnv();
  const response = await handlePush(request({ room, token, production: true, sealed }), env, deps({ status: 410, reason: "Unregistered" }));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { apns: 410, reason: "Unregistered" });

  const offline = await handlePush(request({ room, token, production: true, sealed }), env, deps({ fail: true }));
  assert.equal(offline.status, 502);
});

test("rate limits per room and per token, naming the token only by its hash", async () => {
  const { env } = await makeEnv();
  const names = [];
  const limited = deps({
    limit: async (name) => {
      names.push(name);
      return !name.startsWith("push:");
    },
  });
  const response = await handlePush(request({ room, token, production: true, sealed }), env, limited);
  assert.equal(response.status, 429);
  assert.equal(limited.sent.length, 0, "nothing reaches Apple");
  assert.deepEqual(names, [`push-room:${room}`, `push:${await sha256Hex(token)}`]);
  assert.ok(!names.some((name) => name.includes(token)));
});

test("refuses what is not a push", async () => {
  const { env } = await makeEnv();
  assert.equal((await handlePush(request("not json"), env, deps())).status, 400);
  assert.equal((await handlePush(request({ room }), env, deps())).status, 400);
  assert.equal((await handlePush(request("x".repeat(MAX_BODY + 1)), env, deps())).status, 413);
  assert.equal((await handlePush(request(null, { method: "GET" }), env, deps())).status, 405);
});

// Android: the same sealed blob as a data message through Firebase Cloud Messaging.

import { fcmMessage, fcmOutcome } from "../worker/push.js";

const fcmToken = "dQw4w9WgXcQ:APA91b" + "x".repeat(140);

async function fcmEnv() {
  const pair = await crypto.subtle.generateKey(
    { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" },
    true,
    ["sign", "verify"],
  );
  const der = Buffer.from(await crypto.subtle.exportKey("pkcs8", pair.privateKey)).toString("base64");
  const pem = `-----BEGIN PRIVATE KEY-----\n${der.match(/.{1,64}/g).join("\n")}\n-----END PRIVATE KEY-----\n`;
  const account = { client_email: "nook@project.iam.gserviceaccount.com", private_key: pem, project_id: "nook-test" };
  return { env: { FCM_SERVICE_ACCOUNT: JSON.stringify(account) }, publicKey: pair.publicKey };
}

function fcmDeps({ status = 200, error } = {}) {
  const sent = [];
  return {
    sent,
    fcmCache: {},
    now: () => 1_760_000_000,
    limit: async () => true,
    fetch: async (url, init) => {
      sent.push({ url, init });
      if (url.startsWith("https://oauth2.googleapis.com/")) return new Response(JSON.stringify({ access_token: "ya29.token", expires_in: 3600 }), { status: 200 });
      return new Response(error ? JSON.stringify({ error }) : "{}", { status });
    },
  };
}

test("an Android token only goes to FCM, with the blob as data", async () => {
  assert.equal(parsePushRequest({ room, token: fcmToken, production: true, sealed, service: "fcm" }).value.token, fcmToken, "kept as it is");
  assert.ok(parsePushRequest({ room, token, production: true, sealed, service: "fcm" }).error, "an APNs token is no FCM token");
  assert.ok(parsePushRequest({ room, token: fcmToken, production: true, sealed }).error, "an FCM token is no APNs token");
  assert.ok(parsePushRequest({ room, token: fcmToken, production: true, sealed, service: "gcm" }).error);
  const message = fcmMessage({ token: fcmToken, sealed, urgent: true, collapse: "ab12" });
  assert.deepEqual(message.message.data, { "nook-sealed-d": sealed.d, "nook-sealed-s": sealed.s });
  assert.equal(message.message.android.priority, "HIGH");
  assert.equal(message.message.android.collapse_key, "ab12");
  assert.equal(message.message.notification, undefined, "no text Google could read");
});

test("signs in with the service account and sends through FCM", async () => {
  const { env, publicKey } = await fcmEnv();
  const d = fcmDeps();
  const response = await handlePush(request({ room, token: fcmToken, production: true, sealed, service: "fcm" }), env, d);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { apns: 200 });
  const [oauth, send] = d.sent;
  const assertion = new URLSearchParams(oauth.init.body).get("assertion");
  const [header, claims, signature] = assertion.split(".");
  assert.equal(JSON.parse(fromBase64url(header)).alg, "RS256");
  assert.equal(JSON.parse(fromBase64url(claims)).scope, "https://www.googleapis.com/auth/firebase.messaging");
  assert.ok(await crypto.subtle.verify("RSASSA-PKCS1-v1_5", publicKey, fromBase64url(signature), new TextEncoder().encode(`${header}.${claims}`)));
  assert.equal(send.url, "https://fcm.googleapis.com/v1/projects/nook-test/messages:send");
  assert.equal(send.init.headers.authorization, "Bearer ya29.token");
  // The access token is reused.
  await handlePush(request({ room, token: fcmToken, production: true, sealed, service: "fcm" }), env, d);
  assert.equal(d.sent.filter((s) => s.url.startsWith("https://oauth2")).length, 1);
});

test("Google's answers read as Apple's, so the Mac drops a token that is gone", async () => {
  assert.deepEqual(fcmOutcome(404, { status: "NOT_FOUND", details: [{ errorCode: "UNREGISTERED" }] }), { apns: 410, reason: "Unregistered" });
  assert.deepEqual(fcmOutcome(400, { status: "INVALID_ARGUMENT" }), { apns: 400, reason: "BadDeviceToken" });
  const { env } = await fcmEnv();
  const gone = await handlePush(request({ room, token: fcmToken, production: true, sealed, service: "fcm" }), env, fcmDeps({ status: 404, error: { status: "NOT_FOUND" } }));
  assert.deepEqual(await gone.json(), { apns: 410, reason: "Unregistered" });
  // Without the secret: 501, also when the APNs key is there.
  const { env: apple } = await makeEnv();
  assert.equal((await handlePush(request({ room, token: fcmToken, production: true, sealed, service: "fcm" }), apple, fcmDeps())).status, 501);
  assert.equal((await handlePush(request({ room, token, production: true, sealed }), env, deps())).status, 501, "iPhone push needs the APNs key");
});

test("a body without a length is read only up to the limit", async () => {
  const { env } = await makeEnv();
  let pulled = 0;
  const big = new ReadableStream({
    pull(controller) {
      pulled += 1;
      if (pulled > 1000) return controller.close();
      controller.enqueue(new Uint8Array(1024).fill(32));
    },
  });
  const chunked = new Request("https://relay.example/v1/push", { method: "POST", body: big, duplex: "half" });
  assert.equal(chunked.headers.get("content-length"), null);
  assert.equal((await handlePush(chunked, env, deps())).status, 413);
  assert.ok(pulled < 20, "stopped reading");
});

import { liveActivityPayload, parseLiveActivityRequest } from "../worker/push.js";

test("delivers Live Activity pushes through APNs with liveactivity push type and topic", async () => {
  const { env } = await makeEnv();
  const d = deps();
  const liveToken = "b2".repeat(48);
  const body = {
    kind: "liveactivity",
    room,
    auth: "11".repeat(16),
    token: liveToken.toUpperCase(),
    production: true,
    event: "start",
    timestamp: 1_760_000_000,
    contentState: { phase: "working", title: "Fix build", model: "opus", since: 1_760_000_000 },
    staleDate: 1_760_000_600,
    attributesType: "NookActivityAttributes",
    attributes: { session: "S1", project: "app", agent: "Claude Code", title: "Fix build" },
    alertTitle: "Claude Code",
    alertBody: "Working on Fix build",
    urgent: true,
  };
  const parsed = parseLiveActivityRequest(body);
  assert.equal(parsed.error, undefined);
  assert.equal(parsed.value.token, liveToken);

  const payload = liveActivityPayload(parsed.value);
  assert.equal(payload.aps.event, "start");
  assert.equal(payload.aps["attributes-type"], "NookActivityAttributes");
  assert.deepEqual(payload.aps.alert, { title: "Claude Code", body: "Working on Fix build" });

  const response = await handlePush(request(body), env, d);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { apns: 200 });
  assert.equal(d.sent.length, 1);
  assert.equal(d.sent[0].url, `https://api.push.apple.com/3/device/${liveToken}`);
  assert.equal(d.sent[0].init.headers["apns-push-type"], "liveactivity");
  assert.equal(d.sent[0].init.headers["apns-topic"], "nl.imdigital.nook.companion.push-type.liveactivity");
  assert.equal(d.sent[0].init.headers["apns-priority"], "10");

  assert.ok(parseLiveActivityRequest({ ...body, event: "boom" }).error);
  assert.ok(parseLiveActivityRequest({ ...body, attributesType: "Wrong" }).error);
  assert.ok(parseLiveActivityRequest({ ...body, token: "abc" }).error);
});

test("rejects push when verifyAuth fails", async () => {
  const { env } = await makeEnv();
  const d = { ...deps(), verifyAuth: async () => false };
  const response = await handlePush(request({ room, auth: "11".repeat(16), token, production: true, sealed }), env, d);
  assert.equal(response.status, 403);
  assert.equal(d.sent.length, 0);
});
