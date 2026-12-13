// CloudFront viewer-request function (runtime cloudfront-js-2.0).
// Serves a request only when query parameter `k` is a key the associated KeyValueStore knows;
// anything else gets 403. Two kinds of key are accepted:
//   * a per-family key: the store holds the entry `k-<sha256 hex of the key>` (the value is
//     ignored; only its existence counts), so the store holds hashes, never keys;
//   * LEGACY (removed by the retire PR): the shared key held under `audio-key`, compared in
//     constant time. Every device paired before per-family keys still sends it.
// A `k` that is not 16-128 characters of [A-Za-z0-9_-] (the shape the app accepts) gets 403
// without any store read. The exception is an OPTIONS (CORS preflight) request: the function
// answers it with a 204 at the edge, without a key check and without forwarding to S3 (which
// would reject it). Terraform fills in the store id in the cf.kvs() call below (and only there). Tested by
// function.test.mjs.
import cf from 'cloudfront';

const kvs = cf.kvs('__KVS_ID__');

// The shape of every key we hand out (the app's isValidAudioKey).
const KEY_SHAPE = /^[A-Za-z0-9_-]{16,128}$/;

// Preflight answer; mirrored by CDN_PREFLIGHT_HEADERS in backend/src/mwp/localserver.py.
const PREFLIGHT = {
  statusCode: 204,
  statusDescription: 'No Content',
  headers: {
    'access-control-allow-origin': { value: '*' },
    'access-control-allow-methods': { value: 'GET, HEAD, OPTIONS' },
    'access-control-allow-headers': { value: 'Range' },
    'access-control-max-age': { value: '86400' },
  },
};

// The 403 carries the CORS origin itself (like PREFLIGHT, it is generated here rather than by the
// origin), so a Cast receiver on another origin sees the status instead of a CORS error. The
// local CDN (backend/src/mwp/localserver.py) sends it on every response, 403 included.
const FORBIDDEN = {
  statusCode: 403,
  statusDescription: 'Forbidden',
  headers: { 'access-control-allow-origin': { value: '*' } },
};

// Compares every character of the longer string, so timing does not reveal the matched prefix.
function sameString(a, b) {
  let diff = a.length ^ b.length;
  const n = Math.max(a.length, b.length);
  for (let i = 0; i < n; i++) {
    diff |= (a.charCodeAt(i) | 0) ^ (b.charCodeAt(i) | 0);
  }
  return diff === 0;
}

// The KVS entry name for a family key. `require('crypto')` (runtime 2.0 built-in) is called here,
// inside the caller's try, rather than at the top of the file: if mixing it with `import cf` ever
// fails at run time, only the hashed path fails (closed) and the legacy key keeps working.
function familyName(k) {
  const crypto = require('crypto');
  return 'k-' + crypto.createHash('sha256').update(k).digest('hex');
}

// True when `k` is a key we serve. Sequential awaits on purpose: the promise combinators raise
// memory use. Every failure of a lookup counts as "not this kind of key", never as success.
async function allowed(k) {
  if (!KEY_SHAPE.test(k)) {
    return false;
  }
  try {
    if (await kvs.exists(familyName(k))) {
      return true;
    }
  } catch (e) {
    // fall through to the legacy key; fail closed if that fails too
  }
  // LEGACY (removed by the retire PR).
  let legacy = '';
  try {
    legacy = await kvs.get('audio-key');
  } catch (e) {
    legacy = '';
  }
  return typeof legacy === 'string' && legacy.length > 0 && sameString(k, legacy);
}

// The first `k` value (CloudFront's `.value`), or '' when there is none.
function keyOf(request) {
  const k = request.querystring && request.querystring.k;
  return k && typeof k.value === 'string' ? k.value : '';
}

// Pure decision: null to let the request through, otherwise the response to return
// (the 204 preflight answer for OPTIONS, 403 when the key was not accepted).
// With a repeated `k`, only the first value (CloudFront's `.value`) is checked.
function decide(request, ok) {
  if (request.method === 'OPTIONS') {
    return PREFLIGHT;
  }
  return ok === true ? null : FORBIDDEN;
}

async function handler(event) {
  const request = event.request;
  // A preflight needs no key and no store read.
  const ok = request.method === 'OPTIONS' ? false : await allowed(keyOf(request));
  return decide(request, ok) || request;
}
