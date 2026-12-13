// Unit tests for the CloudFront viewer-request function (run: node --test infra/modules/audio-cdn/).
// function.js is CloudFront Functions JS 2.0 code, not an ES module: it imports `cloudfront`, calls
// the runtime's `require('crypto')` and declares a top-level `handler`. We load its text, drop the
// import, and evaluate it with a stub `cf` (whose KVS is a Map) and Node's own crypto as `require`.
import assert from "node:assert/strict";
import nodeCrypto from "node:crypto";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const source = readFileSync(new URL("./function.js", import.meta.url), "utf8");
// The fixture that also fills the test KVS (infra/modules/audio-cdn/main.tf): dummy values only.
const fixture = JSON.parse(
  readFileSync(new URL("../../../docs/sync-wire-fixtures/audio-key-id.json", import.meta.url), "utf8"),
);

const sha256hex = (s) => nodeCrypto.createHash("sha256").update(s).digest("hex");
const familyName = (k) => `k-${sha256hex(k)}`;

// A KVS stub backed by a Map: `get` throws for a missing key (like the real one), `exists`
// returns a boolean. `fail` makes the named methods throw; `calls` records every read.
function makeKvs(entries, fail = []) {
  const map = new Map(Object.entries(entries));
  const calls = [];
  const check = (method, name) => {
    calls.push([method, name]);
    if (fail.includes(method)) throw new Error("store down");
  };
  return {
    map,
    calls,
    async get(name) {
      check("get", name);
      if (!map.has(name)) throw new Error("key not found");
      return map.get(name);
    },
    async exists(name) {
      check("exists", name);
      return map.has(name);
    },
  };
}

// `require` is injected like `cf`: by default it serves Node's crypto and nothing else.
// `requireFn` replaces it; `noRequire` leaves it undefined, as if the runtime had no `require`.
function load(kvs, { requireFn, noRequire = false } = {}) {
  const kvsIds = [];
  const cf = {
    kvs(id) {
      kvsIds.push(id);
      return kvs;
    },
  };
  const req =
    requireFn ??
    ((name) => {
      assert.equal(name, "crypto", "function.js may require only crypto");
      return nodeCrypto;
    });
  const body = source.replace(/^import cf from ['"]cloudfront['"];?$/m, "");
  assert.notEqual(body, source, "function.js must import cf from 'cloudfront'");
  const returns = `${body}\nreturn { handler, decide };`;
  const exports = noRequire
    ? new Function("cf", returns)(cf)
    : new Function("cf", "require", returns)(cf, req);
  return { ...exports, kvsIds };
}

const KEY = "s3cretKeyValue0123456789abcdefgh";
const FAMILY_A = "familyAKey_0123456789-abcdefghijklmnopqrs";
const FAMILY_B = "familyBKey_0123456789-abcdefghijklmnopqrs";

// The store as it is after PR 1: the legacy entry plus hashed entries for families A and B.
const store = (extra = {}) =>
  makeKvs({ "audio-key": KEY, [familyName(FAMILY_A)]: "1", [familyName(FAMILY_B)]: "1", ...extra });

function event(querystring) {
  return { request: { method: "GET", uri: "/audio/a.m4a", querystring, headers: {} } };
}
const withKey = (k) => event({ k: { value: k } });

async function status(handler, k) {
  const ev = withKey(k);
  const res = await handler(ev);
  return res === ev.request ? "pass" : res.statusCode;
}

test("the store id placeholder appears only in the cf.kvs() call Terraform rewrites", () => {
  assert.equal(source.split("__KVS_ID__").length - 1, 1);
  assert.ok(source.includes("cf.kvs('__KVS_ID__')"));
});

test("the shared fixture is self-consistent and its dummy keys have the shape we serve", () => {
  assert.equal(sha256hex(fixture.key), fixture.keyId);
  assert.equal(familyName(fixture.key), fixture.kvsName);
  for (const k of [fixture.key, fixture.legacyKey]) assert.match(k, /^[A-Za-z0-9_-]{16,128}$/);
  assert.notEqual(fixture.key, fixture.legacyKey);
});

test("the function computes the fixture's kvsName, so the test KVS holds what it looks up", async () => {
  // The same fixture fills the test KVS in Terraform; here the store holds only that name.
  const kvs = makeKvs({ [fixture.kvsName]: "1" });
  const { handler } = load(kvs);
  assert.equal(await status(handler, fixture.key), "pass");
  assert.deepEqual(kvs.calls, [["exists", fixture.kvsName]]);
});

test("allows a family key whose hashed name is in the store, with one read", async () => {
  const kvs = store();
  const { handler, kvsIds } = load(kvs);
  assert.equal(await status(handler, FAMILY_A), "pass");
  assert.deepEqual(kvs.calls, [["exists", familyName(FAMILY_A)]]);
  assert.deepEqual(kvsIds, ["__KVS_ID__"], "Terraform substitutes this placeholder");
});

test("allows the legacy key while audio-key is present (two reads)", async () => {
  const kvs = store();
  const { handler } = load(kvs);
  assert.equal(await status(handler, KEY), "pass");
  assert.deepEqual(kvs.calls, [
    ["exists", familyName(KEY)],
    ["get", "audio-key"],
  ]);
});

test("the legacy key keeps working when the store has no hashed entries at all", async () => {
  const { handler } = load(makeKvs({ "audio-key": KEY }));
  assert.equal(await status(handler, KEY), "pass");
});

test("denies family B once its name is removed, while A is still allowed", async () => {
  const kvs = store();
  const { handler } = load(kvs);
  assert.equal(await status(handler, FAMILY_B), "pass");
  kvs.map.delete(familyName(FAMILY_B));
  assert.equal(await status(handler, FAMILY_B), 403);
  assert.equal(await status(handler, FAMILY_A), "pass");
  assert.equal(await status(handler, KEY), "pass");
});

test("does not accept the unhashed key as a store entry name", async () => {
  // A store entry named after the raw key must not open the door; only `k-<sha256>` does.
  const { handler } = load(makeKvs({ [FAMILY_A]: "1", [`k-${FAMILY_A}`]: "1" }));
  assert.equal(await status(handler, FAMILY_A), 403);
});

test("rejects a wrong k with 403", async () => {
  const { handler } = load(store());
  for (const k of ["", "x", KEY.slice(0, -1), `${KEY}x`, KEY.toUpperCase(), fixture.key]) {
    assert.equal(await status(handler, k), 403, `k=${JSON.stringify(k)}`);
  }
});

test("rejects a missing k with 403 and reads nothing", async () => {
  const kvs = store();
  const { handler } = load(kvs);
  assert.equal((await handler(event({}))).statusCode, 403);
  assert.deepEqual(kvs.calls, []);
});

test("the 403 carries access-control-allow-origin so a Cast receiver can read it", async () => {
  const { handler } = load(store());
  const res = await handler(withKey("wrong"));
  assert.equal(res.statusCode, 403);
  assert.deepEqual(res.headers, { "access-control-allow-origin": { value: "*" } });
});

test("a k of the wrong shape is denied with 0 store calls", async () => {
  const kvs = store();
  const { handler } = load(kvs);
  const bad = [
    "a".repeat(15),
    "a".repeat(129),
    `${KEY}.`,
    `${KEY}%41`,
    `${KEY} `,
    `${KEY}\n`,
    "a".repeat(16) + "=",
    "ünicode".repeat(4),
  ];
  for (const k of bad) assert.equal(await status(handler, k), 403, `k=${JSON.stringify(k)}`);
  assert.deepEqual(kvs.calls, [], "no KVS read for a badly shaped k");
});

test("the shape bounds are inclusive: 16 and 128 characters reach the store", async () => {
  const kvs = store();
  const { handler } = load(kvs);
  for (const k of ["a".repeat(16), "a".repeat(128)]) assert.equal(await status(handler, k), 403);
  assert.equal(kvs.calls.length, 4, "two reads (hashed, then legacy) per valid-shaped junk key");
  const k16 = "b".repeat(16);
  const found = load(makeKvs({ [familyName(k16)]: "1" }));
  assert.equal(await status(found.handler, k16), "pass");
  const k128 = "c".repeat(128);
  const found128 = load(makeKvs({ [familyName(k128)]: "1" }));
  assert.equal(await status(found128.handler, k128), "pass");
});

test("exists throwing falls back to the legacy key, and otherwise fails closed", async () => {
  const kvs = makeKvs({ "audio-key": KEY, [familyName(FAMILY_A)]: "1" }, ["exists"]);
  const { handler } = load(kvs);
  assert.equal(await status(handler, KEY), "pass");
  assert.equal(await status(handler, FAMILY_A), 403, "a family key cannot pass without exists");
});

test("rejects when every store lookup fails", async () => {
  const { handler } = load(makeKvs({ "audio-key": KEY }, ["exists", "get"]));
  assert.equal(await status(handler, KEY), 403);
  assert.equal(await status(handler, FAMILY_A), 403);
});

test("rejects when the legacy lookup fails and the family key is unknown", async () => {
  const { handler } = load(makeKvs({ "audio-key": KEY }, ["get"]));
  assert.equal(await status(handler, KEY), 403);
});

test("both entries absent gives 403", async () => {
  const { handler } = load(makeKvs({}));
  assert.equal(await status(handler, KEY), 403);
  assert.equal(await status(handler, FAMILY_A), 403);
});

test("rejects when the stored legacy key is empty or not a string", async () => {
  for (const legacy of ["", null, 42]) {
    const { handler } = load(makeKvs({ "audio-key": legacy }));
    assert.equal(await status(handler, "x".repeat(20)), 403, `legacy=${JSON.stringify(legacy)}`);
  }
});

// U1: `import cf from 'cloudfront'` mixed with `require('crypto')` is untested on the real runtime
// (the candidate function settles it). If `require` is unavailable or throws, the hashed path
// fails closed and the legacy key must keep working, so no existing device is cut off.
test("when require('crypto') throws, family keys are denied and the legacy key still works", async () => {
  const requireFn = () => {
    throw new ReferenceError("require is not defined");
  };
  const { handler } = load(store(), { requireFn });
  assert.equal(await status(handler, FAMILY_A), 403);
  assert.equal(await status(handler, KEY), "pass");
});

test("when the runtime has no require at all, the legacy key still works", async () => {
  const { handler } = load(store(), { noRequire: true });
  assert.equal(await status(handler, FAMILY_A), 403);
  assert.equal(await status(handler, KEY), "pass");
});

test("decide is pure: null to allow, a 403 response otherwise, 204 for OPTIONS", () => {
  const { decide } = load(store());
  assert.equal(decide({ method: "GET", querystring: {} }, true), null);
  assert.equal(decide({ method: "GET", querystring: {} }, false).statusCode, 403);
  assert.equal(decide({ method: "GET", querystring: {} }, undefined).statusCode, 403);
  assert.equal(decide({ method: "OPTIONS", querystring: {} }, false).statusCode, 204);
});

// CloudFront puts the first value in `.value` and every value in `multiValue`; only the first
// `k` counts, so `k=wrong&k=<key>` is denied and `k=<key>&k=wrong` is allowed.
test("with repeated k, only the first value is checked", async () => {
  const { handler } = load(store());
  const multi = (...vals) => ({
    k: { value: vals[0], multiValue: vals.map((value) => ({ value })) },
  });
  for (const good of [KEY, FAMILY_A]) {
    assert.equal((await handler(event(multi("wrong-but-valid-shape-0", good)))).statusCode, 403);
    const ev = event(multi(good, "wrong-but-valid-shape-0"));
    assert.equal(await handler(ev), ev.request);
  }
});

// CORS preflights (OPTIONS) are answered by the function itself with a 204, whatever `k` is and
// even when the key store fails; the request is never forwarded to S3.
const PREFLIGHT_HEADERS = {
  "access-control-allow-origin": { value: "*" },
  "access-control-allow-methods": { value: "GET, HEAD, OPTIONS" },
  "access-control-allow-headers": { value: "Range" },
  "access-control-max-age": { value: "86400" },
};

test("answers an OPTIONS preflight with a 204 and no key check", async () => {
  const { handler } = load(store());
  for (const qs of [{}, { k: { value: "wrong" } }, { k: { value: KEY } }]) {
    const ev = event(qs);
    ev.request.method = "OPTIONS";
    const res = await handler(ev);
    assert.notEqual(res, ev.request);
    assert.deepEqual(res, {
      statusCode: 204,
      statusDescription: "No Content",
      headers: PREFLIGHT_HEADERS,
    });
  }
});

test("answers an OPTIONS preflight even when the key store fails", async () => {
  const kvs = makeKvs({ "audio-key": KEY }, ["exists", "get"]);
  const { handler } = load(kvs);
  const ev = event({});
  ev.request.method = "OPTIONS";
  assert.equal((await handler(ev)).statusCode, 204);
  assert.deepEqual(kvs.calls, [], "a preflight never reads the store");
});

test("an OPTIONS preflight with a valid k on a failing store makes no store calls", async () => {
  for (const k of [KEY, FAMILY_A]) {
    const kvs = makeKvs({ "audio-key": KEY, [familyName(FAMILY_A)]: "1" }, ["exists", "get"]);
    const { handler } = load(kvs);
    const ev = withKey(k);
    ev.request.method = "OPTIONS";
    const res = await handler(ev);
    assert.equal(res.statusCode, 204);
    assert.deepEqual(kvs.calls, []);
  }
});

test("GET and HEAD without k are still 403", async () => {
  const { handler } = load(store());
  for (const method of ["GET", "HEAD", "POST"]) {
    const ev = event({});
    ev.request.method = method;
    assert.equal((await handler(ev)).statusCode, 403, method);
  }
});
