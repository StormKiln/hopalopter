# Sync wire contract (SyncOp JSON)

Cross-language contract between `MWPCore` (`Sync/SyncOp.swift`) and the Python backend.

## Envelope

Every op is `{"type": <string>, "data": <object>}`. The Swift encoder emits keys sorted
alphabetically at every level. `type` is one of `profile`, `progress`, `state`, `listen`, `favourite`;
unknown types are a decode error (the Swift outbox quarantines such rows). `/sync` responses
name the types the backend accepts in `opTypes` (see "Adding an op type").

## Fields (camelCase)

| type | `data` fields |
|---|---|
| `profile` | `id`, `name`, `avatar` (`{"symbol","colorHex"}`), `sortOrder` (int), `updatedAt`, `deviceId`, `deleted` (bool), `kind` (optional string) |
| `progress` | `profileId`, `episodeId`, `positionSec` (number), `updatedAt`, `deviceId` |
| `state` | `profileId`, `lastEpisodeId`, `updatedAt`, `deviceId` |
| `listen` | `id`, `profileId`, `episodeId`, `completedAt`, `deviceId` |
| `favourite` | `profileId`, `episodeId`, `isFavourite` (bool), `updatedAt`, `deviceId` |

`kind` says whether a listener is a child or a grown-up. The app writes `"kid"` or `"grownUp"`; it is
optional, and part of the profile like its name, so it replaces and loses last-writer-wins with the
rest of the profile. The backend keeps whatever string it is sent (1-32 code points) and leaves it
out when none is sent; it gives the values no meaning. A client treats anyone whose kind is not
`"grownUp"` as a kid: a missing, `null`, unknown or malformed `kind` is a kid, so a profile from a
build from before kinds is a kid. A client keeps an unknown kind (from a newer build) as written, so
an edit that does not change it sends the same value back. `kind` is not a new op type: it needs the
backend deployed first only so that it is stored and forwarded (an older backend accepts the profile
and drops the field).

Upgrading, and known limits:

- **Reading past a dropped kind.** A build from before kinds reads a profile op, drops the kind and
  moves its cursor on, and never sees that op again. So the first launch of a build with kinds reads
  the family's changes again from cursor 0, once (`RereadForListenerKinds`), and a profile arriving with
  the stamp (`updatedAt` and `deviceId`) of the stored one, which is the same write, fills in its
  kind when the stored one is the default (`kid`) and the incoming one is not. It never turns a
  non-default kind back into `kid`.
- **Older builds' edits.** An older client ignores the field when it decodes, and drops it when it
  re-sends the profile after an edit (a rename, a new animal). That later write wins, so a grown-up
  edited on such a build is a kid again on the other devices until it is next saved on a build that
  knows kinds. The same goes for an unknown kind: an older client's edit overwrites it. (A backend
  that kept the stored kind when a winning write has none would close this; it is not done.)

`favourite` is a listener's heart on a story. `isFavourite: false` is an ordinary write that
replaces the heart (never a delete), so it wins or loses last-writer-wins like any other value.
A device hearting a story for several selected listeners sends one op per listener.

### Storage keys

The backend keeps one item per key under the family; a winning write replaces the item and moves
it to a new feed position.

| type | item key | ordering |
|---|---|---|
| `profile` | `PROFILE#<id>` | LWW |
| `progress` | `PROGRESS#<profileId>#<episodeId>` | LWW |
| `state` | `STATE#<profileId>` | LWW |
| `listen` | `LISTEN#<id>` | append-only |
| `favourite` | `FAVOURITE#<profileId>#<episodeId>` | LWW |

Ids never contain `#`, so keys cannot collide.

## Dates

ISO-8601 UTC with exactly three fractional digits and a trailing `Z`, for example
`2026-12-07T19:00:00.123Z`. Instants are floored to whole milliseconds with
`epochMillis(t) = floor(t * 1000 + 0.001)` (the `0.001` absorbs Double representation error).
Swift also accepts dates without fractional seconds on decode; the backend should always send
three digits.

## Last-writer-wins (profile, progress, state, favourite)

For the same key (`id`; `profileId`+`episodeId`; `profileId`; `profileId`+`episodeId` for
`favourite`), compare the incoming and
existing `(updatedAt, deviceId)`:

1. Later millisecond `updatedAt` wins.
2. On an equal millisecond, the greater `deviceId` wins, by plain ASCII (byte-wise) string comparison.
3. If both are equal, the existing value stays.

`deviceId` MUST be a lowercase ASCII UUID string, so every implementation orders it identically.
A device never emits two different writes with the same (millisecond, `deviceId`). Whether the
heart is on or off plays no part in the ordering, so two devices toggling the same story
converge on the write with the greater `(updatedAt, deviceId)`, and replaying an op is a no-op.

## Listen events

Append-only and idempotent by `id`, a lowercase UUID string (Swift's default uppercase
`UUID` encoding is converted on the wire). Replaying an event with a known `id` is a no-op.

## Values

`isFavourite` is a JSON boolean; `0`, `1`, `"true"` and `null` are rejected with `invalid_op`.

`positionSec` is always finite (never NaN or infinity) and `>= 0`; the recorder clamps it to
`0...durationSec` when the duration is known.

## HTTP API

API Gateway HTTP API (payload format 2.0) in front of one Lambda (`mwp.handler`). Every
request and response body is JSON (`Content-Type: application/json`); request bodies are at
most 1 MiB (API Gateway and Lambda also cap requests at 6 MB). Errors from the Lambda are
`{"error": "<code>"}` (plus `index` for `invalid_op` and `device_mismatch`). Only the three routes below exist; the
stage throttles at a burst of 20 and 10 requests per second.

### Gateway-generated errors

API Gateway answers some requests itself, before or instead of the Lambda, with the shape
`{"message": "<text>"}` and **no `error` key**:

- 404 `{"message": "Not Found"}` for any method or path other than the three routes.
- 429 `{"message": "Too Many Requests"}` when the stage throttle is exceeded, or when the
  Lambda is busy: it runs with reserved concurrency 1, so concurrent requests from several
  devices can be throttled.
- 500/502/503/504 (for example `{"message": "Internal Server Error"}` or
  `{"message": "Service Unavailable"}`) for Lambda throttling, timeouts and integration failures.
- 413 or a 5xx for a request over Lambda's 6 MB payload limit (it never reaches the handler).

Clients MUST treat any non-2xx response without an `error` key by its status alone, and MUST
retry 429, 500, 502, 503 and 504 responses and network errors with exponential backoff and
jitter. `/sync` is safe to retry: LWW ops and listen events are idempotent.

### `POST /pair/redeem` (no auth)

Request `{"code": "<6-char pairing code>", "deviceName": "<1-40 code points>"}`. The code is
case-insensitive, single use, and valid for 10 minutes. Response:
`{"familyId", "deviceId", "token", "audioKey", "cdnBase"}`. Keep `token` secret; send it as
`Authorization: Bearer <token>`. `cdnBase` is the CDN origin (`https://<domain>`, no trailing
slash); append `audioKey` to every CDN URL as `?k=<audioKey>`.

**Endpoints via pairing.** The app ships with no hard-coded endpoints. The pairing QR/URL is
`mwp://pair?code=XXXXXX&api=<urlencoded API base URL>`; the app takes the sync API base URL
from `api` and the CDN origin from `cdnBase` in this response, and persists both.

**Audio key.** `audioKey` is per family, opaque, and may change on any `/sync` (a rotation, or
the family moving from the shared key to a key of its own). A family that has no key of its own is
served the shared key. New keys are 43 characters of `[A-Za-z0-9_-]`; clients keep validating 16-128
characters of that set. The CDN refuses a `k` outside that shape with 403 without a lookup. When a
key changes, the previous one keeps working until the operator retires it, so a device that has
not synced yet keeps playing; a request that still gets 403 should refresh the key from `/sync`
and retry. The Lambda reads the family's key on every `/sync` and redeem (strongly consistent), so
a change is seen at once. The shared key is cached for at most 5 minutes.

### `POST /pair/codes` (bearer)

Empty body. Creates a pairing code for the caller's family. Response
`{"code": "<6 chars>", "expiresAt": "<wire date>"}`.

### `POST /sync` (bearer)

Request `{"cursor": <int, 0 at first>, "ops": [<op>, ...]}` with at most 500 ops, each
stamped with the caller's own `deviceId` and with a date no more than 24 h in the future.
Response `{"applied": <int>, "changes": [<op>, ...], "cursor": <int>, "hasMore": <bool>,
"audioKey": "<the family's current audio key>", "opTypes": ["<type>", ...]}`.
`changes` holds at most 500 ops with server sequence greater than `cursor`, in order;
`cursor` is the last one's sequence (the request cursor if there are none). While `hasMore`
is true, call again with the new cursor (and empty `ops`). `changes` may include the caller's
own ops; applying them again is harmless. `opTypes` lists every op `type` this backend accepts
(`profile`, `progress`, `state`, `listen`, `favourite`). Backends from before `favourite` do not
send the field.

### Error codes

| HTTP | `error` | Meaning |
|---|---|---|
| 400 | `invalid_json` | Body is not a JSON object (or bad base64) |
| 400 | `invalid_code` | Pairing code malformed, unknown, used or expired, or issued for a family that has been disabled |
| 400 | `invalid_device_name` | `deviceName` missing, empty after trimming, over 40 code points, or has control/format characters (ZWJ and VS16 are allowed) |
| 400 | `invalid_cursor` | `cursor` is not an integer in `0 ..< 2^63` |
| 400 | `invalid_ops` | `ops` is not an array |
| 400 | `invalid_op` | Op at `index` (body `{"error": "invalid_op", "index": <i>}`) fails the contract or is dated more than 24 h ahead |
| 400 | `device_mismatch` | Op at `index` (body `{"error": "device_mismatch", "index": <i>}`) has a `deviceId` that is not the caller's |
| 401 | `unauthorized` | Missing, malformed, unknown or revoked bearer token |
| 404 | `not_found` | Defensive: unknown route reached the Lambda (API Gateway normally answers first, see above) |
| 405 | `method_not_allowed` | Defensive: known path with a method other than POST reached the Lambda |
| 413 | `too_many_ops` | More than 500 ops |
| 413 | `too_large` | Body over 1 MiB |
| 429 | `rate_limited` | Too many failed redeems from this IP or overall; retry with backoff |
| 500 | `internal` | Unexpected server error; retry with backoff |
| 503 | `busy` | `/pair/redeem`: the family's audio key changed, or a write conflicted, while the request ran, and one retry did not settle it. `/sync`: the family was created with its own key and that key is not live yet. Nothing was consumed (a redeem's code is still valid; a sync applied no ops) and the failed-redeem allowance is not charged. Retry with backoff; clients already retry every 5xx. Clients that do not know the code treat it as any other 503 |

`/sync` is all-or-nothing on validation: if any op is rejected, none are applied.

## Limits and string rules

All length limits count Unicode code points, not UTF-16 units or grapheme clusters. Swift MUST
use `unicodeScalars.count` (not `String.count`). Strings must not contain surrogate code points
(U+D800 to U+DFFF); the backend rejects them in every string field.

| Field | Limit |
|---|---|
| profile `name` | 1-60 code points |
| avatar `symbol` | 1-64 code points |
| ids (`id`, `profileId`, `episodeId`, `lastEpisodeId`) | 1-128 code points, no `#` (this includes a `favourite`'s `profileId` and `episodeId`) |
| avatar `colorHex` | `#RRGGBB` or `#RRGGBBAA` |
| profile `kind` | 1-32 code points when present; `null` counts as absent |
| `sortOrder` | integer in `-2^31 ... 2^31-1` |
| device name (`deviceName`) | 1-40 code points after NFC normalisation and trimming; no category Cc/Cf (except U+200D ZWJ and U+FE0F VS16, kept for emoji sequences), Cs, Co, Cn, Zl or Zp |
| ops per `/sync` request | at most 500 (clients cap uploads at 100) |
| request body | at most 1 MiB |

## Client requirements

- **Retry/backoff.** Retry 429, 500, 502, 503, 504 and network errors with exponential backoff
  and jitter (see Gateway-generated errors). Other 4xx are not retried; 401 means re-pair.
- **Decode individually.** Decode each change op on its own. Skip any that cannot be decoded
  (unknown type, bad shape) but still advance the cursor past them. This is how a client from
  before `favourite` copes with a `favourite` in `changes`: it skips it and moves on.
- **Quarantine.** On `invalid_op` or `device_mismatch`, quarantine the outbox op at `index`
  (it will never succeed) and resend the rest; do not retry the whole batch unchanged.
- **Paging.** While `hasMore` is true, call `/sync` again with the returned cursor and empty
  `ops`. Persist the new cursor only after the changes it covers have been applied locally.
- **Hold back new op types.** Do not upload a type added after the first release (today
  `favourite`) until a `/sync` response lists it in `opTypes`; keep such ops queued, not
  quarantined. Forget what `opTypes` said at the start of every sync run (the backend may have
  been rolled back), so the first `/sync` of a run goes without them (an empty upload is fine)
  and they follow once the response names the type. A response without `opTypes` means the
  backend predates them: keep holding. If a backend refuses such an op with `invalid_op`
  anyway, forget `opTypes` and ask once more before quarantining it; quarantine only if the
  backend names the type again and still refuses the op.
- **Upload cap.** Send at most 100 ops per request (the server accepts 500).
- **Audio key.** Take `audioKey` from every successful `/sync` and replace the stored key; it can
  differ from the one in the previous response.
- **Server-originated ops.** Never re-queue ops that arrived in `changes` into the outbox.
- **Re-pair.** After re-pairing the device has a new `deviceId`: rewrite or drop outbox rows that
  carry the old `deviceId` (the server rejects them with `device_mismatch`).
- **Downloads.** Key downloaded audio by episode id plus `sha256`, not by `audioPath`, which
  changes when an episode is renamed.
- **CDN URLs.** Append `?k=<audioKey>` to every CDN URL: audio, artwork, `catalog.json` and
  URLs handed to Cast. The CDN sends CORS headers (`Access-Control-Allow-Origin: *`, allow
  `Range`, expose `Content-Range, Content-Length, Accept-Ranges`) and answers
  `OPTIONS` preflights (204, at the edge) without a key, so a Cast receiver can fetch with `Range`.

## Adding an op type

`/sync` is all-or-nothing: a backend that does not know a type refuses the whole batch with
`invalid_op`, and a client that sent it would quarantine that op for good. So a new type is
rolled out in this order:

1. **Deploy the backend first** (`make infra-apply`, which ships the Lambda). Old app builds are
   unaffected: they skip the new type in `changes` and still advance the cursor.
2. **Then release the app build that writes the type.** Builds that gate on `opTypes` (see
   "Hold back new op types") are safe even if they reach a device before the backend is
   deployed: the ops wait in the outbox and go out after the backend lists the type.
3. If a build without the gate ever meets an old backend, the backend answers `invalid_op` with
   the op's `index`; the client quarantines that op (it is lost for sync) and resends the rest.

The wire shape of each type has a fixture in `docs/sync-wire-fixtures/` that the backend
(`backend/tests/test_wire.py`) and the Swift client (`SyncOpTests`) both decode and re-encode
identically.
