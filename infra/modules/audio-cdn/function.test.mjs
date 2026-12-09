// Unit tests for the CloudFront viewer-request function (run: node --test infra/modules/audio-cdn/).
// function.js is CloudFront Functions JS 2.0 code, not an ES module: it imports `cloudfront` and
// declares a top-level `handler`. We load its text, drop the import, and evaluate it with a stub.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const source = readFileSync(new URL("./function.js", import.meta.url), "utf8");

function load(kvsGet) {
  const kvsIds = [];
  const cf = {
    kvs(id) {
      kvsIds.push(id);
      return { get: kvsGet };
    },
  };
  const body = source.replace(/^import cf from ['"]cloudfront['"];?$/m, "");
  assert.notEqual(body, source, "function.js must import cf from 'cloudfront'");
  const exports = new Function("cf", `${body}\nreturn { handler, decide };`)(cf);
  return { ...exports, kvsIds };
}

const KEY = "s3cretKeyValue0123456789abcdefgh";

function event(querystring) {
  return { request: { method: "GET", uri: "/audio/a.m4a", querystring, headers: {} } };
}

test("allows the request when k matches the stored key", async () => {
  const { handler, kvsIds } = load(async (name) => {
    assert.equal(name, "audio-key");
    return KEY;
  });
  const ev = event({ k: { value: KEY } });
  assert.equal(await handler(ev), ev.request);
  assert.deepEqual(kvsIds, ["__KVS_ID__"], "Terraform substitutes this placeholder");
});

test("rejects a missing k with 403", async () => {
  const { handler } = load(async () => KEY);
  const res = await handler(event({}));
  assert.equal(res.statusCode, 403);
});

test("the 403 carries access-control-allow-origin so a Cast receiver can read it", async () => {
  const { handler } = load(async () => KEY);
  const res = await handler(event({ k: { value: "wrong" } }));
  assert.equal(res.statusCode, 403);
  assert.deepEqual(res.headers, { "access-control-allow-origin": { value: "*" } });
});

test("rejects a wrong k with 403", async () => {
  const { handler } = load(async () => KEY);
  for (const k of ["", "x", KEY.slice(0, -1), `${KEY}x`, KEY.toUpperCase()]) {
    const res = await handler(event({ k: { value: k } }));
    assert.equal(res.statusCode, 403, `k=${JSON.stringify(k)}`);
  }
});

test("rejects when the key store lookup fails", async () => {
  const { handler } = load(async () => {
    throw new Error("key not found");
  });
  const res = await handler(event({ k: { value: KEY } }));
  assert.equal(res.statusCode, 403);
});

test("rejects when the stored key is empty", async () => {
  const { handler } = load(async () => "");
  const res = await handler(event({ k: { value: "" } }));
  assert.equal(res.statusCode, 403);
});

test("decide is pure: null to allow, a 403 response otherwise", () => {
  const { decide } = load(async () => KEY);
  assert.equal(decide({ querystring: { k: { value: KEY } } }, KEY), null);
  assert.equal(decide({ querystring: {} }, KEY).statusCode, 403);
});

// CloudFront puts the first value in `.value` and every value in `multiValue`; only the first
// `k` counts, so `k=wrong&k=<key>` is denied and `k=<key>&k=wrong` is allowed.
test("with repeated k, only the first value is checked", async () => {
  const { handler } = load(async () => KEY);
  const multi = (...vals) => ({
    k: { value: vals[0], multiValue: vals.map((value) => ({ value })) },
  });
  assert.equal((await handler(event(multi("wrong", KEY)))).statusCode, 403);
  const ev = event(multi(KEY, "wrong"));
  assert.equal(await handler(ev), ev.request);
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
  const { handler } = load(async () => KEY);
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
  const { handler } = load(async () => {
    throw new Error("down");
  });
  const ev = event({});
  ev.request.method = "OPTIONS";
  assert.equal((await handler(ev)).statusCode, 204);
});

test("GET and HEAD without k are still 403", async () => {
  const { handler } = load(async () => KEY);
  for (const method of ["GET", "HEAD", "POST"]) {
    const ev = event({});
    ev.request.method = method;
    assert.equal((await handler(ev)).statusCode, 403, method);
  }
});
