// CloudFront viewer-request function (runtime cloudfront-js-2.0).
// Serves a request only when query parameter `k` equals the shared audio key held in the
// associated KeyValueStore under `audio-key`; anything else gets 403. The exception is an OPTIONS
// (CORS preflight) request: the function answers it with a 204 at the edge, without a key check
// and without forwarding to S3 (which would reject it). Terraform substitutes
// __KVS_ID__ with the store's id. Tested by function.test.mjs.
import cf from 'cloudfront';

const kvs = cf.kvs('__KVS_ID__');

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

// Pure decision: null to let the request through, otherwise the response to return
// (the 204 preflight answer for OPTIONS, 403 for a bad key).
// With a repeated `k`, only the first value (CloudFront's `.value`) is checked.
function decide(request, key) {
  if (request.method === 'OPTIONS') {
    return PREFLIGHT;
  }
  const k = request.querystring && request.querystring.k;
  const value = k && typeof k.value === 'string' ? k.value : '';
  if (typeof key !== 'string' || key.length === 0 || !sameString(value, key)) {
    return FORBIDDEN;
  }
  return null;
}

async function handler(event) {
  let key = '';
  try {
    key = await kvs.get('audio-key');
  } catch (e) {
    key = '';
  }
  return decide(event.request, key) || event.request;
}
