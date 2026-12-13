# Family invites (#134) and per-family audio keys (#135): design

Status: ready for review, revision 4 (three rounds of review folded in; see the revision logs at the end) · 2026-12-13 · Part of epic #133

Sources checked on 2026-12-13:

- AWS CloudFront Developer Guide, "Determine the purpose of your function" (viewer request runs on every request, before the cache is checked), and the Lambda@Edge "CloudFront events" page, which says the same.
- AWS News Blog, "Introducing Amazon CloudFront KeyValueStore" (2023): updates reach the edge within a few seconds.
- AWS CloudFront Developer Guide, "Quotas": the CloudFront Functions and key value store tables.
- AWS CloudFront Developer Guide, "Helper methods for key value stores": `get`, `exists`, `meta`.
- AWS CloudFront Developer Guide, "JavaScript runtime 2.0 features": the `crypto` module.
- AWS CloudFront API Reference, `TestFunction`.
- AWS Service Authorization Reference, "Amazon CloudFront KeyValueStore": IAM actions and the ARN format.
- AWS CloudFront pricing page, KeyValueStore lines.
- botocore 1.44.20 (the version in `backend/uv.lock`): the `cloudfront-keyvaluestore` service model and endpoint rule set.
- Terraform AWS provider 6.75.0 (the version in `infra/envs/prod/.terraform.lock.hcl`).
- segno 1.6.6.
- Live account, read-only, with no identifiers recorded: the KVS holds 1 item of 41 bytes. The function runs `cloudfront-js-2.0` and is LIVE/DEPLOYED with 1 KVS association. The sync API base URL has an empty path. CloudFront standard logging is off on the audio distribution.

## Problem and goals

A second household gets its own family (#133). This needs two things from the backend.

1. **#134 Invite.** A grown-up of ours runs `make family-invite` and hands over a QR image. The image works for days, is single-use and can be revoked. It pairs the new family's first device through the app's existing Connect flow.
2. **#135 Per-family audio keys.** Each family gets its own CDN key, so one family can be cut off (`make family-disable`) without touching another.

Success criteria:

- Invite: works once within its lifetime, and reuse or expiry is refused with a clear message. Revocable with `make family-invite-revoke`. The odds of guessing it over its whole life are no worse than today's pairing code. Neither the code nor the label is ever logged. The PNG is never written inside the repo.
- Keys: family B's key plays and family A's still plays. After B is disabled, B gets 403 and A still plays.
- The existing family keeps playing throughout, with no re-pairing, on every TestFlight build they have, old builds included.
- Still one KVS in the serving path, and `k` stays out of the cache key. A second, test-only KVS holds dummy values for the candidate function; see Rollout.

Non-goals:

- Self-service sign-up.
- Re-enabling a disabled family (issue a new invite to a new family instead).
- Remote wiping of downloaded audio.
- Per-family catalogues.
- The isolation pen test (#136).
- First-run and family switching on a device (#137).

## Context (verified by reading the code at `origin/main` 19b706f)

**Pairing codes.** `backend/src/mwp/auth.py:35-45`:

- 6 characters from a 31-character alphabet, 10-minute TTL.
- Stored in plain text as `PAIR#{code}`.
- Expiry is enforced in conditions; the TTL attribute only does lazy cleanup.

**Redeem.** `auth.py:213-291`:

- Reserves a slot in the per-IP tier (10 failures per 10-minute window) and the global tier (50 per window). A success refunds the slot.
- One `GetItem`, then a 3-item transaction: mark the code used, put the DEVICE, put the TOKEN.

**Tokens and revocation.**

- Tokens are stored only as their SHA-256 (`auth.py:73`, `:239`).
- `authenticate` already reads the DEVICE item with `ConsistentRead` (`auth.py:303`).
- `revoke` sets `revoked` and deletes the TOKEN (`auth.py:363`).

**Audio key.**

- One SSM SecureString, cached for 5 minutes per container (`handler.py:30,56-62`).
- `/pair/redeem` fetches the key before it redeems, so an SSM failure never burns a code (`handler.py:136`).
- `/sync` returns `audioKey` on every success (`handler.py:183-191`).

**Admin CLI.** `backend/src/mwp/admin.py`:

- `family-create`, `pair-code`, `families` (a full-table scan, `auth.py:320`), `devices`, `dump` (strips `_SECRET_ATTRS`, `admin.py:128`) and `revoke`.
- QR codes are made with segno, which writes PNG without Pillow (verified: segno 1.6.6 wrote a 410x410 PNG).

**CDN function.** `infra/modules/audio-cdn/function.js`:

- Reads the KVS entry `audio-key` and compares it with `?k` in constant time.
- Answers OPTIONS with 204.
- Fails closed when the KVS lookup fails.

**CDN Terraform.**

- The KVS and its one key are Terraform resources (`audio-cdn/main.tf:5-14`).
- The key comes from `random_password` in `envs/prod/main.tf:4-14`, which is also the SSM value.

**Function test harness: one exists.**

- `infra/modules/audio-cdn/function.test.mjs` strips `import cf from 'cloudfront'`, injects a stub `cf.kvs` and tests `handler` and `decide`.
- Run by `make infra-test` (`Makefile:323`) in CI (`.github/workflows/ci.yml:90`).

**DynamoDB table.**

- One table, `pk`/`sk`, with the LSI `bySeq`. Only items that carry `seq` enter the change feed (`repo.py:22-44`).
- New items without `seq` stay out of the feed.

**App.**

- `PairingLink` accepts `mwp://pair?code=<exactly 6>&api=<allowlisted https host>` (`Packages/MWPKit/Sources/MWPKit/Sync/PairingLink.swift:46`).
- A typed code needs an API base from a scanned or pasted link, or from the paired family (`PairingFlow.swift:126`). So **a fresh device cannot use a typed code today**.
- The QR scanner hands any payload to `flow.open(url)` (`App/Sources/Views/ConnectDeviceView.swift:194-199`).
- `mwp://` links from the system Camera arrive through `onOpenURL` (`App/Sources/MagicWoodsPlayerApp.swift:17`).

**App: the audio key.**

- The key is validated as 16-128 bytes of `[A-Za-z0-9_-]` (`SyncAPI.swift`, `isValidAudioKey`).
- It is replaced from every `/sync` (`SyncEngine.swift:375-381`).
- `onAudioKeyChanged` updates the endpoint and reloads Cast (`AppContainer.swift:392-398`).
- All three have existed since the initial commit (`git log -S`), so **every TestFlight build already takes a new key from sync**.
- The app has **no 403 → resync path**: a 403 from the CDN does not trigger a sync.

**App: downloads.** These build a fresh URL from the current endpoint (`DownloadManager.swift:771`). There is no stored resume URL holding an old key.

**Work in flight.** `feat/family-switch` (#137) has uncommitted changes to `FakeSyncServer.swift` and `SyncEngineTests.swift`. The app PR here touches `PairingLink`, `PairingFlow` and `SyncAPI`, so merge one after the other.

## Options considered

### Q1. The invite secret

Today's guess odds over a code's life:

- 31^6 is 8.9e8 (29.7 bits).
- A 10-minute code spans at most two fixed rate windows, so at most 100 global failures can be made against it.
- That gives 100 / 8.9e8 = **1.1e-7**.

For a 14-day invite:

- 14 days is 2016 windows of 50 failures, or about 100,850 guesses.
- Matching the same odds needs a space of at least 9.0e11.

| Option | Secret(s) | Guess odds over 14 days | Typed fallback | Notes |
|---|---|---|---|---|
| A. Reuse `PAIR`, longer TTL | 6 chars (29.7 bits) | 1.1e-4 (1000x worse) | yes | Fails the entropy criterion. Rejected. |
| B. One invite code, 8 chars | 31^8 = 8.5e11 (39.6 bits) | 1.2e-7 | yes | Just short of parity at 14 days. |
| **C. One invite code, 10 chars** | 31^10 = 8.2e14 (49.5 bits) | **1.2e-10** (about 900x better than today) | yes, typed as `XXXXX-XXXXX` | One secret, one redeem path, same alphabet. |
| D. 256-bit token in the QR plus a 10-char typed code | two | set by the typed code (same as C) | yes | Two secrets for one invite. The weaker one sets the strength, so there is no gain for twice the code. |
| E. 256-bit token only | one | negligible | **no** | Drops the typed code the issue asks for. |

### Q2. Where the per-family key lives (the Lambda read path)

| Option | Read path per `/sync` | Cost | Ops | Notes |
|---|---|---|---|---|
| **S1. DynamoDB item `FAMILY#{fid}/AUDIOKEY`** | +1 `GetItem` (strongly consistent, 0.5 RCU) | about $0 at family scale | none new | Same table and IAM as today. Encrypted at rest. Backups (PITR) hold the key, which is the same exposure as the KVS legacy entry today. |
| S2. SSM SecureString per family | +1 `GetParameter` + KMS decrypt, or a cache | free tier (standard), 40 TPS default | IAM on a path wildcard; the family id lands in the parameter name | More moving parts. A cache delays disable. |
| S3. Secrets Manager per family | +1 `GetSecretValue` | $0.40 per secret per month plus calls | rotation machinery unused | Overkill. |
| S4. Derived key: HMAC(master in SSM, family id ‖ generation) | SSM (cached) + compute | free | one master secret | Leaking the master leaks every family. Rotating the master rotates everyone. That couples the families, which is the thing #135 removes. |

### Q3. How the CDN function finds a family's key

| Option | KVS key | KVS value | Function work | Notes |
|---|---|---|---|---|
| **F1. Hash lookup** | `k-` + hex(SHA-256(audio key)) | `1` | 1 hash + 1 `exists()` | The KVS holds no secrets, only hashes of 256-bit random keys. The name is non-reversible and unlinkable to the family. The key stays opaque to clients. No timing-sensitive compare. |
| F2. Key id prefix in the key (`<kid>-<secret>`) | random `kid` | the secret, in plain text | 1 `get()` + a constant-time compare | The KVS holds the secrets in plain text (as today). The client-visible key format changes meaning. |
| F3. One KVS JSON value listing every key | `audio-keys` | JSON array | 1 `get()` + a scan | Capped by the 1 KB value limit. Every change rewrites the shared value under the ETag. Rejected. |

### Q4. Who writes the KVS

Verified in botocore 1.44.20: the KVS data-plane endpoint rule set requires **SigV4A**, so the Python client needs `awscrt`. The `backend/uv.lock` environment does not have it today.

| Option | Credentials | Lambda impact | Notes |
|---|---|---|---|
| **W1. Admin CLI only** | the operator's admin profile | none: no KVS IAM, no `awscrt` in the zip | Key changes are operator actions anyway: issue, disable, retire. |
| W2. The sync Lambda | a new IAM grant `cloudfront-keyvaluestore:PutKey/DeleteKey/DescribeKeyValueStore` on the KVS ARN (no condition keys exist) | native `awscrt` wheel in the arm64 bundle; a public-facing function gains edge write rights | No user-facing flow needs it. |

## Decision

1. **Invite: option C.** The invite is a separate type with one 10-character code from the existing alphabet. It lasts 7 days by default (`DAYS=1..14`) and is stored only as its SHA-256. The same code goes in the QR (`mwp://pair?code=<10>&api=…`) and is printed for typing as `XXXXX-XXXXX`.
   - What we give up: the QR-only path is no stronger than the typed one.
   - What would change my mind: if typed invites are never wanted, drop to option E (256-bit token, QR only).
2. **Keys: S1 + F1 + W1.**
   - Each family has a 256-bit random key (32 bytes, base64url without padding, 43 characters) in a DynamoDB `AUDIOKEY` item.
   - The KVS holds `k-<sha256 hex>` → `1` for every key that may play.
   - Only the admin CLI writes the KVS.
   - What we give up: one extra DynamoDB read per `/sync`, and `awscrt` as a dev-group dependency.
   - What would change my mind: a need for in-app self-service disable (then W2).
3. **Migration: additive first, retire last.**
   - The function accepts hashed per-family entries **and** the legacy plain-text `audio-key` entry.
   - The Lambda returns the family key when the family has one, otherwise the legacy key.
   - The legacy key is retired by an explicit, gated step: a check target, then a Terraform PR.
4. **Rate limits: shared.** Invites use the existing redeem tiers, as the issue asks. The accepted residual risk in `auth.py:43-44` (global-tier lock-out) now also covers a pending invite (see the threats table).
5. **Every key ever written to the KVS is tracked until it is deleted.** Each family's AUDIOKEY item holds `liveKeyIds`, the set of key ids whose KVS names may exist. An id is added **before** its KVS put and removed only **after** its KVS delete succeeds. Disable deletes every name in the set. A family may have at most one previous key, so a second rotation is refused until `family-audio-retire-previous` has run. A reconcile check finds KVS names that no family records.

## Design

### Data model (DynamoDB `mwp-sync`; none of these items carry `seq`)

| Item | pk / sk | Attributes | Notes |
|---|---|---|---|
| META (changed) | `FAMILY#{fid}` / `META` | + `label` (string, optional), + `disabledAt` (ms, optional) | The label is only ever written here. |
| AUDIOKEY (new) | `FAMILY#{fid}` / `AUDIOKEY` | `keyedAtCreation` (bool), `state` (absent until the first promote, then `active`; or `disabled`), `audioKey` and `keyId` (64 hex) for the current key, `pendingKey` and `pendingKeyId` (only during an issue), `previousKeyId` (at most one), `liveKeyIds` (string set), `createdAt`, `updatedAt` | There is no `pending` state: an issue in progress is shown only by the pending fields, and never changes what the family is served. `keyedAtCreation` is true for families made by `family-create` or `family-invite` from PR 3 on; such a family never falls back to the shared key. `liveKeyIds` is every key id whose KVS name may exist: current, pending, previous, and any left by an interrupted run. Add `audioKey` and `pendingKey` to `_SECRET_ATTRS` in `admin.py:128`. |
| DEVICE (changed) | `FAMILY#{fid}` / `DEVICE#{did}` | + `audioKeyId`, + `audioKeyAt` (ms), + `lastSeenAt` (ms) | `audioKeyId` is the key last sent to the device. The device counts as having it only after a later sync (`lastSeenAt > audioKeyAt`). |
| INVITE (new) | `INVITE#{sha256hex(code)}` / `INVITE` | `familyId`, `inviteId` (uuid4), `createdAt`, `expiresAtMs`, `ttl` (s, = expiry + 1 day), `used` (bool), `revoked` (bool), `usedAt`, `revokedAt`, `deviceId` | Source of truth for redeem and revoke. Expiry is enforced in conditions. |
| Invite index (new) | `FAMILY#{fid}` / `INVITE#{inviteId}` | `codeHash`, `createdAt`, `expiresAtMs`, `ttl` | Lets revoke and list query one partition, without scanning. Written in the **same `TransactWriteItems`** as the INVITE item. Add `codeHash` to `_SECRET_ATTRS`. |

Effect on existing readers:

- `list_families` counts only `META` and `DEVICE#` (`auth.py:334-337`), so it is unaffected.
- `changes_since` reads the LSI, so it is unaffected.
- `dump` prints the new items minus the secret attributes.

**Key id.** `keyId = hex(sha256(utf8(audioKey)))`. The KVS name is `"k-" + keyId` (66 bytes, well under the 512-byte key limit). The same function covers the legacy key, so devices on the legacy key show as "legacy" in status.

### Redeem (`POST /pair/redeem`)

**Normalising the code.** Trim, uppercase, and remove `-` and whitespace. Then:

- 6 characters: the existing PAIR path.
- 10 characters: the INVITE path.
- Anything else: `invalid_code`, with no table read (keep `test_malformed_code_does_not_read_pair`).

**Rate slot.** `_reserve` runs before either path, as today. A success refunds; any failure, including `invite_used` and `invite_expired`, keeps the slot.

**INVITE path.**

1. `GetItem INVITE#{sha256(code)}` with `ConsistentRead`. If missing, `invalid_code`.
2. Get the family's key **before** the transaction (from AUDIOKEY, else the legacy SSM key). A failure here burns nothing, keeping the rule in `handler.py:136`.
3. `TransactWriteItems`, in this order. Every condition item sets `ReturnValuesOnConditionCheckFailure=ALL_OLD`, so a cancellation carries the item as it was when the check failed.
   1. `Update INVITE`: set `used`, `usedAt`, `deviceId`. Condition: `used = false AND revoked = false AND expiresAtMs > :now AND familyId = :fid`.
   2. `ConditionCheck META`: `attribute_exists(pk) AND attribute_not_exists(disabledAt)`.
   3. `ConditionCheck AUDIOKEY`, matching what `current()` returned:
      - Family key: `#state = :active AND keyId = :kid`. Pending fields from a rotation in progress do not affect it.
      - Legacy key: `attribute_not_exists(pk) OR (attribute_not_exists(keyId) AND keyedAtCreation = :false AND attribute_not_exists(#state))`. This still passes while a first issue for the legacy family is in progress or after an ABORT.
   4. `Put DEVICE`, with `audioKeyId`, `audioKeyAt` and `lastSeenAt` set.
   5. `Put TOKEN`, with `attribute_not_exists(pk)`.
4. Classify a cancellation from `CancellationReasons[i]` (index as above) and the returned `Item`, never from the earlier read:
   - Item 0, `ConditionalCheckFailed`: `invite_used` if the returned item has `used = true`, else `invite_expired` (expired or revoked).
   - Item 1, `ConditionalCheckFailed`: `invalid_code`. A disabled family is not disclosed.
   - Item 2, `ConditionalCheckFailed`, classified from the returned AUDIOKEY:
     - `state = disabled`: `invalid_code`.
     - Any other shape: the family's key changed between our read and the transaction. Examples: a first issue promoted, a rotation promoted, or the item was created by a first issue's step 1 with pending fields only. Read the key again with `current()` and retry the whole transaction **once**. If it fails the same way again, answer `503 busy`.
     - Every AUDIOKEY shape therefore maps to a rule. None falls through to a 500.
   - Any reason `TransactionConflict`: retry once, then `503 busy`.
   - Anything else: re-raise, which becomes `500 internal`.
   - `503 busy` refunds the rate slot (the caller did nothing wrong) and burns nothing, because the transaction was cancelled. Clients already retry any 5xx.

**PAIR path.** Unchanged, plus three things:

- The same META and AUDIOKEY `ConditionCheck`s, so codes for a disabled family are refused.
- The same cancellation classification (`ALL_OLD`, retry once, `503 busy`), with item 0 mapping to `invalid_code` as today.
- `audioKeyId`, `audioKeyAt` and `lastSeenAt` on the new DEVICE.

Response: unchanged. `audioKey` is the family's key.

Routing on length alone is safe: a 10-character code is never a valid 6-character code. Separate error codes for used and expired invites only tell someone who already holds a real code; unknown codes stay `invalid_code`.

### Sync (`POST /sync`)

1. `authenticate`. It already reads DEVICE; extend `Device` with `audio_key_id`, `audio_key_at` and `last_seen_at`.
2. `key = family_keys.current(family_id)`, before any op is applied, as today. It reads AUDIOKEY with `ConsistentRead=True`, so a disable or promote is seen at once.
   - `state = disabled`: `unauthorized`. This is unreachable in practice (every device is revoked) and is defence in depth.
   - A current `keyId` (`state = active`): that key. Pending fields from a rotation in progress are ignored.
   - No current `keyId` (no AUDIOKEY at all, or only a first issue's pending fields), with `keyedAtCreation` absent or false: the legacy key, while the existing `AUDIO_KEY_PARAM` env var is set. One name, unchanged. A legacy family therefore keeps syncing and pairing normally while its first issue runs, if it stops, and after ABORT.
   - No current `keyId` with `keyedAtCreation = true`: `503 busy`. This is a family created keyed whose first key is not live yet. `family-create` and `family-invite` hand out a code only after the promote, so a device here means an issue run was interrupted; `RESUME=1` fixes it.
   - No current `keyId`, not keyed at creation, after retirement (no `AUDIO_KEY_PARAM`): raise. The client gets `500 internal`, and the error is logged with no ids. The PR 7 gate makes this unreachable.
3. Update the DEVICE marker in one `UpdateItem` (condition `attribute_exists(pk)`) when any of these holds:
   - `audio_key_id != key.key_id`: set `audioKeyId`, `audioKeyAt = now` and `lastSeenAt = now`.
   - `last_seen_at <= audio_key_at`: this is the first sync after a key was sent, so set `lastSeenAt = now`. This is the proof that the device finished the earlier sync.
   - `now - last_seen_at > 1 h`: refresh `lastSeenAt`.

   That is at most two writes per key change plus one per device-hour. A failure is logged with no ids and ignored, because the marker is advisory.

A device **has** its family's current key when `audioKeyId == keyId AND lastSeenAt > audioKeyAt`. Status, retire-previous and the legacy retire check all use this rule. A device that was sent the key but never synced again does not count.

New module `backend/src/mwp/audiokeys.py`, the one source of truth used by both the handler and the admin CLI:

- `new_key()`
- `key_id(key)`
- `kvs_name(key_id)`
- `FamilyKeys(table, legacy: Callable[[], str] | None)` with `current(fid)`, `begin_issue(fid)`, `promote(fid, key_id)`, `forget(fid, key_id)`, `disable(fid)` and `has_key(device, family)` (the delivery rule above).

The SSM legacy fetch and its 5-minute cache move out of `_Deps` into the `legacy` callable.

### Edge (CloudFront Function, `function.js`)

```js
import cf from 'cloudfront';
const crypto = require('crypto');            // runtime 2.0 built-in; see Unknowns U1
const kvs = cf.kvs('__KVS_ID__');
const KEY_SHAPE = /^[A-Za-z0-9_-]{16,128}$/;  // the app's isValidAudioKey; no KVS read otherwise

async function allowed(k) {
  if (!KEY_SHAPE.test(k)) return false;
  try {
    if (await kvs.exists('k-' + crypto.createHash('sha256').update(k).digest('hex'))) return true;
  } catch (e) { /* fall through, fail closed */ }
  // LEGACY (removed by the retire PR): the shared key, compared in constant time.
  let legacy = '';
  try { legacy = await kvs.get('audio-key'); } catch (e) { legacy = ''; }
  return legacy.length > 0 && sameString(k, legacy);
}
// decide(request, ok) stays pure: OPTIONS → 204; !ok → 403; else null.
```

- Requests with a family key cost 1 KVS read. Legacy-key requests and junk with a valid shape cost 2 until retirement; junk with a bad shape costs 0.
- KVS reads are $0.03 per million, with 2M free per month (AWS pricing page). At family scale the cost is effectively unchanged.
- Sequential `await` follows AWS's guidance (promise combinators raise memory use; the limit is 2 MB).
- The function grows by about 0.5 KB against the 10 KB limit.
- Viewer-request functions run on every request, before CloudFront checks its cache (AWS Developer Guide), so a removed key also stops cached objects.
- `k` stays out of the cache key, so families share cached objects.

### Writing the KVS (admin only)

New module `backend/src/mwp/edgekeys.py`:

- `EdgeKeys` protocol with `put(name)`, `delete(name)`, `names()`.
- `KvsEdgeKeys` uses `boto3.client("cloudfront-keyvaluestore")`. It finds the store ARN with `cloudfront.describe_key_value_store(Name="mwp-audio-keys")`, so nothing new is output and no ARN is printed.
- Every write does `DescribeKeyValueStore` (for the ETag) and then `PutKey`/`DeleteKey` with `IfMatch`. On `ConflictException` or 412 it retries up to 5 times with jitter.
- `delete(name)` treats `ResourceNotFoundException` for the **key** as success, but only after `DescribeKeyValueStore` in the same call has proved the store itself exists. A wrong or missing store is an error, never a silent success.
- `names()` pages `ListKeys` and returns only names starting with `k-`.
- Errors are reported as the exception class name only. The KVS ARN, which contains the account id, is never printed.
- `FakeEdgeKeys` is a dict, for tests.
- `LocalEdgeKeys` is a no-op under `MWP_LOCAL=1`; the local CDN reads AUDIOKEY items directly.

Imported only by `admin.py`, so the Lambda never loads `awscrt`.

Add `awscrt` (as `botocore[crt]`) to the `dev` dependency group. `uv run mwp-admin` installs it; `backend-package` exports with `--no-dev` (`Makefile:309`), so the Lambda zip is unchanged.

Terraform keeps owning only the legacy `audio-key` entry, through `aws_cloudfrontkeyvaluestore_key`, which manages that one key and nothing else. **Never use `aws_cloudfrontkeyvaluestore_keys_exclusive`**: it would delete every per-family entry. Add a comment in `audio-cdn/main.tf` saying so.

### Admin commands (Makefile targets; nothing secret on stdout unless noted)

| Target | Does |
|---|---|
| `family-audio-key FAMILY= [RESUME=1\|ABORT=1]` | Issue, or rotate. See "Issuing a key" below. **Refused while `previousKeyId` or `pendingKeyId` is set**, so a family never has more than one previous key in flight. |
| `family-audio-status [FAMILY=]` | Per family: keyed, legacy, issue in progress or disabled; the size of `liveKeyIds`. Per non-revoked device: which key it **has** under the delivery rule (current, previous, legacy or none) and `lastSeenAt`. Then runs the reconcile check. Exits non-zero if any device does not have its family's current key, or if reconcile finds anything. |
| `family-audio-reconcile [DELETE_ORPHANS=1]` | Reads in a fixed order: **first** KVS `names()`, **then** a strongly consistent scan (`ConsistentRead=True`) of every AUDIOKEY's `liveKeyIds`. Any name present at `names()` time was put after its id was recorded, so the later scan must see that id; the reverse order could mistake a fresh issue for an orphan. Reports counts and the affected family ids, never key ids or keys. **Orphans** are `k-` names that no family records. **Missing** ids are recorded by a family but absent from the KVS; that is expected only for a pending id whose put failed. With `DELETE_ORPHANS=1`: **refused while any family has a `pendingKeyId`**. Otherwise, before each delete, it re-checks with a strongly consistent read that no family records the id (a scan filtered on `contains(liveKeyIds, :id)`), and skips it if one does. Orphans should be impossible, because ids are recorded before the put; reconcile is the backstop. |
| `family-audio-retire-previous FAMILY=` | Refuses unless every non-revoked device in the family has the current key. Then KVS `delete(k-<previousKeyId>)`, then removes the id from `liveKeyIds` and clears `previousKeyId`. A family whose earlier key was the **legacy** key has no `previousKeyId`: the legacy key is retired only by PR 7. |
| `audio-legacy-retire-check` | Exits 0 only if every enabled family is `active` and every non-revoked device has its family's current key. It gates PR 7. |
| `family-disable FAMILY= [YES=1]` | Asks you to type the family id unless `YES=1`. (1) META `disabledAt`, which blocks every code. (2) Revoke unused invites. (3) Revoke every device (existing `Auth.revoke`). (4) **One** `UpdateItem` on AUDIOKEY, before any KVS name is deleted: `SET #state = :disabled` and `REMOVE pendingKey, pendingKeyId`, with `ReturnValues=ALL_OLD`. The returned item is the snapshot: every id in `liveKeyIds` plus `pendingKeyId`, and, in memory only, the current and pending keys for the poll. Any running issue now fails its promote and deletes its own name. (5) Delete every snapshotted name from the KVS, removing each id from `liveKeyIds` only after its delete succeeds (not-found counts as success). (6) Confirm with `names()` that none of the **snapshotted** ids remain in the KVS. Then poll `HEAD` with the snapshotted current key (and pending key, if any; only these two are stored in plain text) until 403, and print the elapsed time. Idempotent and safe to re-run; a re-run finishes whatever is still in the set. **Refuses a family that has neither a current key nor `keyedAtCreation`**: such a family is served the legacy key, and cutting that off would cut off everyone. **Warns** if any device last had the legacy key, which stays live until PR 7. |
| `family-invite LABEL= [DAYS=7] [OUT=~/Downloads]` | Create a family (META with `label`), issue its key (the full sequence below, without the settle wait because there are no devices yet), then create the invite. |
| `family-invite FAMILY= [DAYS=] [OUT=]` | Re-invite an existing, enabled family. Revokes that family's older unused invites first, so a family has at most one live invite. |
| `family-invite-revoke FAMILY= [INVITE=]` | Query the family's `INVITE#` index items. For each one (or only the one named), `UpdateItem` on `INVITE#{codeHash}` / `INVITE` with `SET revoked = :t, revokedAt = :now` and condition `attribute_exists(pk) AND used = false`. A failed condition is reported as "already used or gone" and skipped. A later redeem of that code gets `invite_expired`. |
| `family-families` | Adds `label`, `invite` (`pending until <date>`, `used` or `-`) and `state` columns. |

`family-create` also issues a key at creation from PR 3 on.

**Issuing a key** (`family-audio-key`, and inside `family-invite` and `family-create`):

0. **At family creation** (`family-create`, `family-invite LABEL=`): one `TransactWriteItems` puts META and an AUDIOKEY item holding only `keyedAtCreation = true`. The existing legacy family never gets this flag.
1. **Record the intent first.** Generate the key. `UpdateItem AUDIOKEY`: `SET pendingKey, pendingKeyId, updatedAt, keyedAtCreation = if_not_exists(keyedAtCreation, :false)`, `ADD liveKeyIds :id`. **`state` is not touched**: a legacy family keeps getting the shared key and an active family keeps getting its current key. Condition: `attribute_not_exists(previousKeyId) AND attribute_not_exists(pendingKeyId) AND (attribute_not_exists(#state) OR #state <> :disabled)`.
2. **KVS** `put(k-<pendingKeyId>)`. Then re-read AUDIOKEY with `ConsistentRead`. If `pendingKeyId` no longer contains our id (a disable or ABORT ran meanwhile), delete the name again and stop with an error.
3. **Prove it works.** Always poll `HEAD catalog.json?k=<pending>` on our nearest edge until 200 (timeout 10 minutes), even for a family with no devices. If the family has devices, also wait `SETTLE` (default 60 s, about ten times the "few seconds" AWS gives for propagation) for the other edges.
4. **Promote.** `UpdateItem AUDIOKEY`: `SET audioKey = pendingKey, keyId = pendingKeyId, #state = :active`, and `previousKeyId = <old keyId>` when there was an old **family** key. `REMOVE pendingKey, pendingKeyId`. Condition: `pendingKeyId = :id AND (attribute_not_exists(#state) OR #state <> :disabled)`. **Whenever promote fails**, whether from a disable, an ABORT, or anything else, issue deletes its own KVS name before it exits with an error. A disable that snapshotted the id deletes it too, and a second delete is harmless.

Devices pick up the new key on their next sync.

If a run stops after step 1, the id is already in `liveKeyIds`, so disable and reconcile still cover it:

- `RESUME=1` continues from step 2 (both steps are idempotent).
- `ABORT=1` restores what step 1 found:
  1. Delete the KVS name.
  2. `REMOVE pendingKey, pendingKeyId`, `DELETE liveKeyIds :id`.
  3. If step 1 had created the item, delete it. That is the case when nothing else is left: no `keyId`, no `state`, no `previousKeyId`, `attribute_not_exists(liveKeyIds)` (DynamoDB removes a string set when its last element is deleted, because a set cannot be empty) and `keyedAtCreation = false`. The delete is conditional on exactly that shape. The legacy family is then back to having no AUDIOKEY item, as before the run.
  4. A `keyedAtCreation` item keeps its flag.
  5. An active family keeps its current key; `state` was never changed.

A KVS put that succeeded when a later DynamoDB write failed is therefore never untracked.

**Invite output.**

- The INVITE item and its family index item are written in one `TransactWriteItems`: `Put INVITE` with `attribute_not_exists(pk)` (a hash collision retries with a new code) and `Put` of the index item.
- Two files in `OUT`: `mwp-invite-<first 8 of inviteId>.png` (segno, error level M, scale 10) and a `.txt` beside it holding the typed code, the expiry and two lines of instructions.
  - Each file is created with `os.open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)`, so it never overwrites an existing file and is never readable by others, even for an instant. segno writes into that file object.
- Neither the label nor the code is ever in a file name.
- The command refuses an `OUT` whose real path is inside the repository (`git rev-parse --show-toplevel` of `backend/`).
- Stdout shows only the family id, invite id, expiry and the two paths. The code and the QR are **not** printed to the terminal, unlike `pair-code`.

**Label rules.** 1-40 code points, cleaned like a device name (`auth.py:113`). The help text says "non-personal, e.g. `Family B`". The label lives only on META; the Lambda never reads it.

### App (#134)

**`PairingLink`.**

- Normalise by dropping whitespace and `-` and uppercasing.
- Accept a length of 6 **or 10**, with the same alphabet.
- Expose `isInvite` (length 10).

**`PairingFlow`.**

- The typed-code API base falls back to `https://<host>` when there is no session or paired base **and** the policy allowlists exactly one host. The base URL has an empty path (verified live).
- This lets a fresh device type an invite.
- `badCodeText` mentions both forms.

**`SyncAPI.mapFailure`.** Map `(400, "invite_used")` → `.inviteUsed` and `(400, "invite_expired")` → `.inviteExpired`.

**`PairingFailure`.**

- `.inviteUsed`: "This invite has already been used. Ask whoever sent it for a new one."
- `.inviteExpired`: "This invite has expired. Ask whoever sent it for a new one."
- `.invalidCode` gets an invite-specific message when `link.isInvite`, because "Ask on a connected phone" is wrong for a first device.

**`createPairingCode`** stays 6-only: `/pair/codes` never returns invites.

**Old builds** reject a 10-character link with "That link didn't work". That is acceptable: invitees install the current TestFlight build, and old builds never send invite codes.

### Wire contract changes (`docs/sync-wire-contract.md`)

1. **`POST /pair/redeem`.** `code` is a 6-character pairing code (10 minutes) or a 10-character invite code (1-14 days). Both are case-insensitive and single-use; `-` and whitespace are ignored.
2. **New errors.**
   - 400 `invite_used`: the invite was already redeemed.
   - 400 `invite_expired`: the invite expired or was revoked.
   - 503 `busy` (redeem and `/sync`): a key change or a write conflict raced the request. Nothing was consumed; retry with backoff. Clients already retry every 5xx (`SyncAPI.mapFailure`).
   - `invalid_code` keeps its meaning (malformed, unknown, or used/expired pairing code) and also covers codes for a disabled family.
   - Clients that do not know the new codes treat them as a generic 400, which is today's behaviour for unknown codes.
3. **Pairing link.** `mwp://pair?code=<6|10>&api=<urlencoded API base>`.
4. **`audioKey`.** It is per family, opaque, and may change on any `/sync` (rotation or migration). New keys are 43 characters of `[A-Za-z0-9_-]`. Clients keep validating 16-128 characters of that set and replace the stored key from every `/sync`, as already required.
5. **CDN.** `k` outside 16-128 characters of `[A-Za-z0-9_-]` is refused with 403 without a lookup.
   - After a family is disabled, its key gets 403 within the propagation time.
   - During a rotation the previous key keeps working until `family-audio-retire-previous`.
   - Replace the "Audio key rotation" paragraph with the per-family procedure.
6. **No new request or response fields.**
7. **New fixture** `docs/sync-wire-fixtures/audio-key-id.json`: `{key, keyId, kvsName}`. Python (`audiokeys.py`) and the function harness both check it, so the edge and the backend hash identically.

## Security

### Trust boundaries

- App ↔ sync API: TLS, bearer tokens, unauthenticated redeem.
- App or Cast receiver ↔ CDN: `?k`.
- Operator ↔ AWS: the admin profile.
- Admin CLI → KVS.

### Threats and mitigations

| Threat | Mitigation |
|---|---|
| Guessing a live invite | 49.5 bits, single-use, 14 days at most. The shared per-IP and global failure tiers give odds of at most 1.2e-10 over 14 days, against 1.1e-7 for today's code. |
| Leaked invite image | Single-use: the real household sees `invite_used` and calls us. Follow the burned-invite runbook step below before disabling anything. Revocable at any time. At most one live invite per family. |
| Lock-out of a pending invite through the global rate tier | **Accepted risk**, the same one `auth.py:43-44` already accepts for pairing codes. An attacker with many source IPs can keep the global failure tier (50 per 10 minutes) full and block every redeem, including a pending invite, for as long as they keep at it. Guessing stays infeasible. The invite outlives a short attack (7 days by default), and we can re-invite. If it is ever seen in the API access log, give invites their own global tier. |
| Table read access (backup, scan output) | Invite codes are stored only as SHA-256. A 49.5-bit code is brute-forceable offline in GPU-days, but anyone who can read the table already sees every family's audio key and device list, so hashing only guards against casual exposure. Audio keys are plain text in the table, as the shared key is in the KVS today. |
| KVS read access | Hashes of 256-bit keys only, once the legacy key is retired. |
| One family leaks its key | Only that family's key; `family-disable` cuts it off without touching anyone else. |
| Disabled family keeps access | Devices revoked (401). META `disabledAt` blocks every outstanding code. **Every** KVS name the family ever had is deleted: `liveKeyIds` records each id before its put, a second rotation is refused while a previous key exists, and reconcile catches anything untracked. So every key the family held gets 403 after propagation. Downloaded files remain on the device: accepted, because sharing the audio was approved and there is no DRM. |
| Stale or orphaned KVS entries | `family-audio-reconcile` (also run by `family-audio-status`) lists `k-` names that no family records and can delete them. |
| Lambda compromise | The Lambda gets **no** KVS rights (W1), and its IAM is unchanged until retirement, when the SSM grants are removed. |
| Secrets in logs | Codes, keys and labels are never logged. The API access log has no body or headers (`sync-api/main.tf:187-197`). CloudFront standard logging is off (verified). The local CDN strips the query string (`localserver.py:59`). Tests assert `caplog` contains no key, code or label. |
| Secrets in operator output | Every admin helper that fetches a CDN URL holding `?k=` (`cdn-check`, `family-audio-check`, the polls in issue and disable) prints only the HTTP status, the elapsed time, or the exception **class name**, never the URL or the message, which can contain it. `cdn-function-test` never prints `TestFunction` output (see Rollout). |
| Privacy | No household names. Labels are non-personal and live only on DynamoDB META. KVS names do not derive from the family id. No ids in repo, issues or file names. |

### For #136 (isolation proof) and #137 (switching), not solved here

- **A grown-up in family B can hand a B code (pairing code or invite) to a device in family A.** If someone on that A device accepts it, the device joins B. The server never mixes the families: the device gets a new device id and token in B, and its old A token stays valid until revoked. The risk is on the device: its local listeners, places and downloads (from A) join B (`PairingFlow.joiningListeners`, the replace warning).
  - #136 should list this in its scope and test it.
  - #137 owns what local data crosses over, and whether the old A credential is revoked on switch.

## Performance and operations

**Budgets.**

- `/sync` gains 1 `GetItem` (about 5 ms) and, once per key change, 1 `UpdateItem`.
- Redeem gains 1 `GetItem` and 2 `ConditionCheck`s.
- At the edge, 1 SHA-256 and 1 KVS read. Record `ComputeUtilization` from `TestFunction` and keep it under 50%.
- KVS: 67 bytes per entry (66-byte name, 1-byte value) against the 5 MB store limit, room for about 78,000 entries. A family holds at most 2 entries: current plus previous, or current plus pending, since an issue is refused while a previous key exists. That is room for about 39,000 families.

**Observability.**

- `family-audio-status` for migration progress, issues in progress, and reconcile results (orphan and missing KVS names).
- `family-disable` prints the measured cut-off time.
- The Lambda logs, with no ids, when a family has no key after retirement.

**Rollout order.** See the task breakdown. Every step before retirement is additive. The function is tested on a **candidate function with its own test KVS** first. No real secret is ever involved:

- `mwp-audio-keys-test`: a second KVS. Terraform fills it from the committed, non-secret fixture `docs/sync-wire-fixtures/audio-key-id.json` (`jsondecode(file(...))`). A static check in `backend/tests/test_infra_parity.py` parses `audio-cdn/main.tf` and fails unless every `aws_cloudfrontkeyvaluestore_key` whose value comes from the fixture has `key_value_store_arn = aws_cloudfront_key_value_store.test.arn`. Dummy keys can therefore never reach the serving store. The store holds:
  - a dummy `audio-key` entry (the legacy path);
  - `k-<sha256(dummy family key)>` (the hashed path).
- `mwp-audio-auth-candidate`: the same `function.js`, associated with the test KVS and not attached to the distribution. A function may have only one KVS, which is why the candidate needs its own.
- `make infra-apply-cdn-candidate`: `terraform apply -target` on the test KVS, its two keys and the candidate.
- `make cdn-function-test`, using the fixture's dummy values:
  - Runs `TestFunction` (stage LIVE) on the candidate with six events: OPTIONS, no `k`, a junk `k`, a badly shaped `k`, the dummy legacy key, and the dummy family key.
  - Expects 204, 403, 403, 403, pass and pass.
  - From the result it parses only `ComputeUtilization` and, from `FunctionOutput`, whether the request passed or which `statusCode` it got. It prints only those two values per event.
  - It never prints `FunctionOutput`, which echoes the request including `querystring.k`, nor `FunctionSummary` (the KVS ARN contains the account id), nor execution logs or raw error text. Errors are reported by exception class.
  - This exercises the hashed path at the edge before PR 1 reaches the distribution, which settles U1 and U2.
- Only after it passes, run `make infra-apply`.
- Then `make cdn-check` against the distribution: `HEAD catalog.json` with the real legacy key (read from SSM in-process) must give 200. A junk key and **both dummy fixture keys** must give 403, which proves the dummies are not in the serving store. It prints only the statuses.

The test KVS and the candidate stay as a permanent fixture for later function changes. AWS pricing has no per-store charge for KeyValueStore, only edge reads and API calls, so the test store costs a few API calls per apply. The distribution still uses exactly one KVS. #135's "one KVS" acceptance line should be read as "one KVS in the serving path" (open question 6).

**Rollback windows.** Two events close windows:

- **E1:** the first family key is issued. This is the operator step after PR 3, or the first `family-invite`/`family-create` run.
- **E2:** a family whose devices never held the legacy key (family B) exists.

| PR | Safe to revert | After | Why |
|---|---|---|---|
| 1 (function) | until E1 | **roll forward only** | The old function knows only `audio-key`, so every keyed family would get 403. |
| 2 (Lambda read path) | until E1 | **roll forward only** | The old Lambda returns the shared key to every family. Before E2 that only undoes the migration; after E2 it hands family B the shared key, and cutting B off would then mean rotating the key for everyone. |
| 3 (admin, local CDN) | always | | Operator-side only. Keys already in the KVS and DynamoDB keep working. **After reverting PR 3, do not create families until it is re-landed.** The old `family-create` would make a family with no AUDIOKEY item, which would be served the shared key. |
| 4 (disable) | always | | Operator-side only. |
| 5 (backend invites) | always | | The old redeem refuses 10-character codes as `invalid_code`. Unused invites stop working; nothing leaks. |
| 6 (app) | n/a | | A TestFlight build is not reverted. Ship a fixed build. |
| 7 (retire) | never | | The shared key is destroyed. That is why it is last and gated. |

A function bug found after E1 is fixed forward: change `function.js`, test it on the candidate, then apply. The candidate step makes this a matter of minutes.

## Test strategy

**Backend unit tests (pytest + moto, `make backend-test`).**

- `audiokeys`:
  - `new_key` shape (43 characters, the app's charset).
  - `key_id` and `kvs_name` against the shared fixture.
  - `current()` covers:
    - active, including with pending fields;
    - no item (legacy);
    - pending fields only and not keyed at creation (legacy);
    - `keyedAtCreation` with no current key (`busy`);
    - no current key after retirement (raises);
    - disabled.
  - Issue records the id in `liveKeyIds` **before** the KVS put. Assert the order with `FakeEdgeKeys`, which records calls against the table state.
  - Promote sets `previousKeyId` only when the old key was a family key, never for the legacy key.
  - A second rotation is refused while `previousKeyId` or `pendingKeyId` is set.
  - `RESUME=1` and `ABORT=1` after a stop at each step.
  - ABORT restores the prior shape: the item is deleted when step 1 created it, a `keyedAtCreation` item keeps its flag, and an active family's current key is untouched.
  - After the put, an id that is no longer pending (disabled or aborted meanwhile) gets its KVS name deleted again.
  - Promote fails on a disabled family, and issue then deletes its own KVS name.
  - `current()` issues its AUDIOKEY `GetItem` with `ConsistentRead=True` (assert on the recorded call).
  - **Legacy family during its first issue** (stopped after step 1 and after step 2) and **after ABORT**:
    - `/sync` returns 200 with the legacy key, never `busy`;
    - a pairing code redeems with the legacy key;
    - a redeem racing the promote retries once and gets the new family key.
  - The delivery rule: sent but not synced again means not delivered; a later sync means delivered; the marker writes happen at most twice per key change and once per device-hour.
- Invites:
  - Created with the hash stored and no plain code anywhere in the table (scan and grep).
  - Redeems once; the second redeem gives `invite_used`.
  - Expiry boundary (`expiresAtMs` exact) gives `invite_expired`.
  - After `family-invite-revoke` (by family, and by invite id), a redeem of that code gets `invite_expired`; revoking an already used or missing invite reports "already used or gone" and changes nothing.
  - INVITE and its index item are written in one transaction: a failure injected on the second leaves neither.
  - Classification uses the `ALL_OLD` item: an invite used between our read and the transaction gives `invite_used`, not `invite_expired`.
  - Malformed lengths 7-9 and 11 give `invalid_code` with no read.
  - Hyphenated and lower-case input is accepted.
  - A failure keeps the rate slot; a success refunds.
  - The global tier counts invite and pair failures together.
  - Re-invite revokes older unused invites.
  - `DAYS` outside 1..14 is refused.
  - The label is validated and stored only on META.
- Redeem against a disabled family: both 6- and 10-character codes give `invalid_code`.
- Concurrent disable: a `disabled` AUDIOKEY returned by `ALL_OLD` gives `invalid_code`.
- An `ALL_OLD` AUDIOKEY with pending fields only (a first issue started after our read) retries once and succeeds with the legacy key.
- Concurrent rotation: a stale AUDIOKEY `keyId` retries once with the new key and succeeds; if it is stale twice, the redeem gets `503 busy` and the rate slot is refunded.
- `TransactionConflict` gives one retry, then `503 busy`, never `invalid_code` or `500`.
- Sync:
  - Returns the family key.
  - Returns the legacy key for an unkeyed family.
  - Writes the delivery marker once and not on the next sync.
  - A marker write failure still returns 200.
  - A key read failure applies no ops.
- Admin, with `FakeEdgeKeys`:
  - `family-audio-key` order: `liveKeyIds` updated, then KVS put, then the HEAD poll (always, even with no devices), then promote.
  - Status and its exit codes.
  - `retire-previous` refuses while any device has not synced after `audioKeyAt`.
  - Reconcile reads `names()` before the consistent scan. Simulate an issue that records and puts between the two reads; it is not reported as an orphan.
  - Reconcile: an orphan name is reported and, with `DELETE_ORPHANS=1`, deleted; a pending id whose put failed is reported as missing.
  - `DELETE_ORPHANS=1` is refused while any family has a pending id.
  - An id recorded between the report and the delete is skipped by the per-delete consistent re-check.
  - `family-disable` ordering (PR 4):
    - One `UpdateItem` sets `disabled` and removes the pending fields before any KVS delete.
    - The deletes and the `names()` confirm cover the snapshot (`liveKeyIds` plus `pendingKeyId`).
    - An issue racing the disable, with its put before step 4 and its promote after, ends with its name gone from the KVS.
  - The static check fails when a fixture-fed KVS key points at the serving store.
  - `family-disable` deletes every id in `liveKeyIds`, is idempotent, refuses an unkeyed family and warns about devices that last had the legacy key.
  - `delete` of a missing key succeeds; `delete` against a missing store fails.
  - `invite-revoke` by family and by invite.
  - The PNG and `.txt` are created with `O_EXCL` and mode 0600 in `OUT`, and an existing file is not overwritten. `OUT` inside the repo is refused. Stdout has no code.
  - The HEAD helpers: a stubbed HTTP error whose message contains the URL is printed as its class name only.
- `caplog` and stdout contain no key, code or label in any of the above.
- Infra parity (`test_infra_parity.py`): Lambda env vars still match. After retirement, `AUDIO_KEY_PARAM` is gone from both sides.

**`function.test.mjs` (the existing harness, `make infra-test`).**

- Inject Node's `crypto` the same way `cf` is injected (strip `require('crypto')`, pass `node:crypto`). Make the KVS stub a map that supports `get` and `exists`.
- Cases:
  - A family key (its hashed name present) is allowed.
  - The legacy key is allowed while `audio-key` is present.
  - Family B is denied after its name is removed while A is still allowed.
  - A bad shape (15 or 129 characters, `.`, `%`) is denied with **0** KVS calls.
  - `exists` throwing falls back to the legacy branch and otherwise fails closed.
  - Both entries absent gives 403.
  - OPTIONS still gives 204 when the store fails.
  - Repeated `k`: only the first is checked.
  - The shared fixture's `kvsName` equals the function's computation. The same fixture fills the test KVS, so the harness and the live candidate test check the same values.

**Two-family integration (pytest, one moto table, `FakeEdgeKeys`, `tests/test_two_families.py`).**

1. Family A is legacy with a device.
2. `family-invite` for B; redeem it.
3. B's `audioKey` is not the legacy key; A's sync still returns the legacy key.
4. Issue A's key; A's sync returns it, and status is clean.
5. Feed the `FakeEdgeKeys` contents into the function harness (through a JSON snapshot that the Node test reads from a temp path given by env) and check that A's key, B's key and the legacy key are allowed.
6. **Double rotation, then disable.** Rotate B from K1 to K2. A second rotation is refused while K1 is previous. Run `retire-previous` once B's device has synced twice, then rotate K2 to K3. Inject a failure after the KVS put of a fourth key K4, so it is pending. Now B's `liveKeyIds` holds K3 and K4. Disable B.
   - The harness, given the `FakeEdgeKeys` snapshot, denies K1, K2, K3 and K4 (403) and allows A.
   - B's devices get 401, and B's codes and invite are refused.
   - Reconcile reports no orphans and nothing missing.
7. A's data and sync are untouched.

**App (`make kit-test`).**

- `PairingLinkTests`: 10-character codes and the hyphen and space forms are accepted; 7-9 and 11 are rejected.
- `PairingFlowTests`: the single-host typed fallback (on with exactly one host, off with 0 or 2), and the new failure messages.
- `SyncAPITests`: the `mapFailure` cases.
- `FakeSyncServer`: invite codes.

**Local end to end (`make e2e-local`).**

- The local CDN accepts the legacy key or any active AUDIOKEY item from the local table (a scan with a 2 s cache).
- Add `family-invite-local`.
- Extend `e2e-local.sh`: a second family through an invite, then device 3 plays.

**Live checks after each deploy (operator, `AWS_PROFILE=personal`; output is statuses and timings only).**

- PR 1:
  - `cdn-function-test` on the candidate with the test KVS: 204, 403, 403, 403, pass, pass, with `ComputeUtilization` recorded.
  - After `infra-apply`, `make cdn-check` (prints statuses only): the real legacy key from SSM, in-process, gives 200; a junk key and both dummy fixture keys give 403.
  - Play a story that is not downloaded on one existing device.
- PR 2: an existing device syncs (pull to refresh or foreground), and `family-audio-status` shows it delivered (legacy).
- Key issue for the existing family:
  - `family-audio-key FAMILY=<existing>`, then `family-audio-check FAMILY=` (HEAD with the family key): 200.
  - Each existing device foregrounds and plays.
  - Status converges over days.
- PR 4: a disable drill on a throwaway family C created through `family-invite` and paired on a simulator build. Play, then `family-disable`.
  - Record the time to 403. This checks the "few seconds" from AWS against our edges, and tunes `SETTLE`.
  - A still plays.
- PR 5 and PR 6: the real invite.
  - Install from TestFlight on a test device and scan the PNG; check the typed form.
  - `invite_used` on a second scan.
  - `family-families` shows the label and 1 device.
- Retirement:
  - `audio-legacy-retire-check` gives 0, then apply.
  - Legacy key: 403 after propagation. A and B keys: 200.
  - Every device plays.

## Known / Inferred / Unknown

**Known (verified this session).**

- The current code paths and file references above.
- KVS data-plane calls need SigV4A, which botocore implements through `awscrt`; `awscrt` is absent from the current environment.
- Quotas (AWS docs):
  - Function: 10 KB maximum size, 2 MB maximum memory.
  - KVS: 512 B per key, 1 KB per value, 5 MB per store, 1 KVS per function, 50 keys or 3 MB per update request.
- Runtime 2.0 `crypto`: `createHash` supports `sha256` and `hex`/`base64`/`base64url`; it is loaded with `require('crypto')`.
- `kvs.exists()` returns a boolean.
- KVS IAM actions `cloudfront-keyvaluestore:{DescribeKeyValueStore,GetKey,ListKeys,PutKey,DeleteKey,UpdateKeys}` on `arn:…:cloudfront::<acct>:key-value-store/<id>`, with no condition keys.
- `TestFunction` tests the DEVELOPMENT or LIVE stage and reports `ComputeUtilization`.
- KVS reads cost $0.03 per million with 2M free per month; KVS API calls cost $1 per 1,000. There is no per-store charge (accepted in review of revision 2).
- Live: 1 KVS item; the function is on runtime 2.0; the API base has no path; CDN standard logging is off.
- Every app build since the initial commit replaces the key from `/sync`.
- segno writes PNG without Pillow.
- Viewer-request functions run on every request, before CloudFront checks its cache (AWS Developer Guide). So a deleted key also blocks cached objects.
- AWS says KVS updates reach the edges within a few seconds (launch blog). It publishes no SLA.
- `TestFunction` returns `FunctionOutput` (the event as the function returns it, including the query string) and `FunctionSummary` (including the KVS ARN). Both are treated as sensitive and never printed.
- `SyncEngine` saves the new `audioKey` and cursor together, after applying a response (`SyncEngine.swift:373-376`).

**Inferred.**

- `exists()` is billed as one read.
- Invitees on an internal TestFlight group always run the latest build.
- Delivery proof is "a sync after the one that sent the key". A device whose first response was lost resends; the server sends the key again on that sync and on every later one. A device could still in theory fail to store a key on two syncs in a row. The soak before retirement covers that.

**Unknown (each has a verification step).**

- **U1.** Whether `import cf from 'cloudfront'` and `require('crypto')` can be mixed in one runtime 2.0 function. AWS examples show each on its own. The first `cdn-function-test` on the candidate settles it; the fallback is `import crypto from 'crypto'`.
- **U2.** Whether `TestFunction` reads the associated KVS. The candidate's test KVS settles it with no secret involved: the dummy-key events pass only if it does. If it does not, the hashed path is first proved by `cdn-check` against the distribution right after PR 1's apply, while the legacy key still works.
- **U3.** The worst-case propagation time to every edge, beyond AWS's "a few seconds". The disable drill measures it at our nearest edge, and `SETTLE` (60 s) leaves a wide margin.
- **U4.** Whether moto supports `cloudfront-keyvaluestore`. The design does not depend on it (`FakeEdgeKeys`).
- **U5.** How long old TestFlight builds stay installed and unsynced. `family-audio-status` shows it. A device that never syncs blocks retirement until it is revoked.

## Task breakdown (PR order; migration-safe first)

Each PR is small, has its own tests and ships alone.

| # | PR | Files | Tests | Closes |
|---|---|---|---|---|
| 1 | **CDN accepts hashed per-family keys alongside the shared key.** Includes the test KVS (filled from the fixture), the candidate function, `cdn-function-test` (status and `ComputeUtilization` only), `cdn-check`, and the `keys_exclusive` warning comment. Revertable until E1. | `infra/modules/audio-cdn/{function.js,function.test.mjs,main.tf,variables.tf}`, `Makefile`, `infra/README.md`, `docs/sync-wire-fixtures/audio-key-id.json`, `scripts/cdn_function_test.py` | harness cases above | part of #135 |
| 2 | **Backend: per-family key read path with legacy fallback, and delivery markers** (`audioKeyId`, `audioKeyAt`, `lastSeenAt`). Includes the META/AUDIOKEY `ConditionCheck`s on the PAIR path, the `ALL_OLD` classification and `503 busy`. Revertable until E1. | `backend/src/mwp/{audiokeys.py,handler.py,auth.py}`, `backend/tests/{test_audiokeys.py,test_handler.py,test_auth.py}`, `docs/sync-wire-contract.md` (`audioKey` per family) | `audiokeys`, sync and redeem cases | part of #135 |
| 3 | **Admin: issue (intent first, always poll), rotate (one previous at most), resume and abort, status, reconcile, retire-previous; KVS writer; local CDN reads family keys.** Adds `awscrt` to the dev group; `family-create` issues a key. Then the **operator step**: `family-audio-key` for the existing family, which is E1. | `backend/src/mwp/{edgekeys.py,admin.py,localserver.py}`, `backend/pyproject.toml`, `uv.lock`, `Makefile`, `backend/tests/{test_admin.py,test_localserver.py}` | admin and local cases | part of #135 |
| 4 | **`family-disable`** (deletes all of `liveKeyIds`), plus the two-family integration test with the double rotation, and the disable drill. | `admin.py`, `auth.py` (disable helpers), `tests/test_two_families.py`, `function.test.mjs` (snapshot input), `Makefile`, `docs/sync-wire-contract.md` | two-family test | **closes #135** |
| 5 | **Backend invites**: the INVITE and index items (one transaction), the redeem path, `invite_used`/`invite_expired`, `family-invite`, `family-invite-revoke` (conditional on `used = false`), labels in `family-families`, PNG and `.txt` output (`O_EXCL`, 0600). | `auth.py`, `handler.py` (`_AUTH_STATUS`), `admin.py`, `Makefile`, `tests/{test_auth.py,test_handler.py,test_admin.py}`, `docs/sync-wire-contract.md`, `infra/README.md` | invite cases | part of #134 |
| 6 | **App: accept invites.** The 10-character link and hyphen forms, the single-host typed fallback, the invite failure messages, and `family-invite-local` with the e2e extension. It can be built alongside PR 5, but must be in a TestFlight build before an invite is handed over. | `Packages/MWPKit/Sources/MWPKit/Sync/{PairingLink,PairingFlow,SyncAPI}.swift`, their tests, `FakeSyncServer.swift`, `scripts/e2e-local.sh`, `Makefile` | kit tests, e2e-local | **closes #134** |
| 7 | **Retire the shared key.** Gated on `audio-legacy-retire-check`. Removes the legacy branch in `function.js`, `aws_cloudfrontkeyvaluestore_key.audio_key`, `random_password`, the SSM parameter, the `audio_key` variable, `AUDIO_KEY_PARAM` and the SSM/KMS IAM statements, the Lambda fallback and the local legacy path. Updates docs. | `infra/**`, `handler.py`, `audiokeys.py`, `localserver.py`, `test_infra_parity.py`, docs | parity and harness | new follow-up issue (to open) |

Why this order:

- PRs 1-3 change nothing anyone sees: no family has a key until the operator issues one.
- Per-family keys are live (PR 3) and disable works (PR 4) **before the first invite is handed over**. Family B therefore never holds the shared key, and cutting it off never means rotating keys for everyone.
- Retirement is last and needs a passing check.

## Runbook notes (for #139)

**Burned invite.** The household reports "This invite has already been used".

1. Run `make family-devices FAMILY=<id>`.
2. If the only device is one the household recognises (they scanned twice, or a phone was reset): nothing leaked.
   - For a second device, they use **Add a device** on the first one.
   - If the first device was reset or lost, `make family-revoke` the old device, then `make family-invite FAMILY=<id>` to re-invite the same family.
3. If there is a device they do not recognise: someone else redeemed it.
   - `make family-disable FAMILY=<id>` (nothing of theirs is in it yet).
   - `make family-invite LABEL=<new label>` for a fresh family.
   - Deliver the new invite by a different route.

**Rotating a family's key.**

1. `make family-audio-key FAMILY=`.
2. Wait until `make family-audio-status FAMILY=` is clean.
3. `make family-audio-retire-previous FAMILY=`.

A second rotation before step 3 is refused.

**After any interrupted key command.** Run `make family-audio-status`. Its reconcile section shows issues in progress, missing ids and orphans. Finish with `RESUME=1` or `ABORT=1`. The legacy family keeps playing on the shared key until then.

## Open questions (need a human decision)

1. **Typed invite code at all?** The design keeps it (10 characters, as the issue asks) and adds the single-host typed fallback in the app. If the QR alone is enough, drop the typed form and use a 256-bit token (option E). That would also remove the app fallback.
2. **Typed fallback to the sole allowlisted host.** This changes how a fresh device behaves: a code typed with no link goes to the one built-in host. Is that acceptable?
3. **Retirement soak.** How long after the status check is clean before PR 7: 7 days, or as soon as it passes? And may we revoke a device that never syncs so it stops blocking retirement?
4. **Disabled family's downloads.** Accept that downloaded stories stay playable on a disabled family's devices (no DRM), or ask the app (#137) to delete downloads when a sync returns 401?
5. **Issue tracking.** Close #135 at PR 4 and open a follow-up issue for retirement (as proposed), or keep #135 open until PR 7?
6. **Second, test-only KVS.** #135 says "Cost unchanged (one KVS)". The candidate function needs its own KVS of dummy values, so the function can be tested without real secrets. The serving path still has one KVS. Is the test store acceptable?

## Revision 2 changes (review of PR #140)

- **H1. Every key the KVS has ever held for a family is now tracked and deleted on disable.**
  - AUDIOKEY gains `liveKeyIds`, `pendingKey`/`pendingKeyId` and the `pending` state. Revision 3 removed the `pending` state.
  - Issue records the id before the KVS put, always polls until 200, then promotes. It can be resumed or aborted.
  - A rotation is refused while a previous or pending key exists.
  - Disable deletes every id in `liveKeyIds`.
  - New `family-audio-reconcile` (also inside `family-audio-status`) finds orphan `k-` names.
  - The two-family test gains a double rotation with an interrupted issue, then disable, with every old key denied.
- **M1.** New rollback-window table. PRs 1 and 2 are roll-forward only once the first family key exists (E1). The legacy fallback applies only to families with no AUDIOKEY item.
- **M2.**
  - The candidate function now has its own test KVS filled from the committed dummy fixture, so no real key is used in `TestFunction` and the hashed path is tested before deploy.
  - `cdn-function-test` prints only status and `ComputeUtilization`, never `FunctionOutput`, `FunctionSummary`, logs or raw errors.
  - U2 is settled by that test.
- **M3.**
  - Revoke is now spelled out: `UpdateItem INVITE#{codeHash}/INVITE` with `SET revoked`, `revokedAt` and condition `attribute_exists(pk) AND used = false`.
  - The INVITE item and its index item are written in one `TransactWriteItems`.
  - The revoke test asserts that a later redeem gets `invite_expired`.
- **L1.** Cancellations are classified from `ReturnValuesOnConditionCheckFailure=ALL_OLD`. A stale AUDIOKEY `keyId` and `TransactionConflict` retry once, then return a new `503 busy` that refunds the rate slot. Added to the wire contract.
- **L2.** New runbook step for a burned invite: check `family-devices` before disabling.
- **L3.** A device counts as having a key only after a later sync (`lastSeenAt > audioKeyAt`). `lastSeenAt` is written at most once per device-hour, plus on the first sync after a key change.
- **L4.**
  - A legacy previous key is never recorded as `previousKeyId`; only PR 7 retires it.
  - KVS delete treats a missing key as success only after proving the store exists.
- **L5.** Issue always polls HEAD until 200 after the KVS put, including for families with no devices. `SETTLE` (now 60 s) applies only when there are devices.
- **N1.** New threats row: global-tier lock-out of a pending invite is an accepted risk.
- **N2.**
  - Viewer request running before the cache is now Known, citing the AWS Developer Guide.
  - Propagation is "a few seconds" per the AWS launch blog. U3 now covers only the worst case.
- **N3.** One env var name, `AUDIO_KEY_PARAM`. `LEGACY_AUDIO_KEY_PARAM` is gone.
- **N4.**
  - HEAD helpers print only status, timing or the exception class, never the URL.
  - Invite files are created with `os.open(O_WRONLY|O_CREAT|O_EXCL, 0o600)`.
- **N5.** New section listing for #136 (and #137) that B's grown-up can hand a B code to an A device.

## Revision 3 changes (re-review of f2b8a97)

- **R2-H1 (first issue broke the legacy family).**
  - The `pending` state is gone. Issue step 1 never touches `state`. An issue in progress shows only in the pending fields.
  - `current()` treats "no current `keyId`" as legacy while `AUDIO_KEY_PARAM` is set. It answers `503 busy` only for a family created keyed (`keyedAtCreation`, written with META in one transaction by `family-create` and `family-invite`), and raises only after retirement.
  - ABORT restores what it found: it deletes the item if step 1 created it, keeps a `keyedAtCreation` item's flag, and leaves an active family's key alone.
  - The redeem AUDIOKEY condition for a legacy family allows an item with pending fields only. Every `ALL_OLD` AUDIOKEY shape is classified: disabled gives `invalid_code`; anything else retries once, then `503 busy`.
  - New tests: sync and pairing for the legacy family during its first issue and after ABORT, and a redeem racing the promote.
  - The "no device can exist yet" text is replaced with an accurate one.
- **R2-M1 (reconcile could delete a live key).**
  - Reconcile reads `names()` first, then a strongly consistent scan of `liveKeyIds`.
  - `DELETE_ORPHANS` is refused while any family has a pending id.
  - Each delete is preceded by a strongly consistent re-check that no family records the id.
  - Tests for each of these.
- **R2-L1.**
  - Promote's condition adds `#state <> :disabled`.
  - Disable REMOVEs the pending fields.
  - After the put, issue re-reads AUDIOKEY consistently and deletes the name again if its id is no longer pending.
- **R1.** "No per-store charge" moved to Known.
- **N-a.** A static check that every fixture-fed KVS key references the test store. `cdn-check` now requires 403 for both dummy keys on the distribution.
- **N-b.** A family holds at most 2 KVS entries, which is room for about 39,000 families.
- **N-c.** A failed revoke reports "already used or gone".

## Revision 4 changes (nits on 9785856)

- **L-a.**
  - Disable step 4 is now one `UpdateItem`, run before any KVS delete. It sets `disabled`, REMOVEs the pending fields and returns `ALL_OLD`.
  - That snapshot (`liveKeyIds` plus `pendingKeyId`) drives the deletes and the step 6 confirm.
  - Issue deletes its own name whenever promote fails.
  - An ordering test is added to PR 4's list.
- **L-b.** `current()` reads AUDIOKEY with `ConsistentRead=True`, with a unit test that asserts it.
- **N-a.** ABORT's delete condition now uses `attribute_not_exists(liveKeyIds)`, because DynamoDB string sets cannot be empty.
- **N-b.** The rollback table now says: after reverting PR 3, do not create families until it is re-landed.

## Implementation notes

- **PR 2, F1.** The legacy-key AUDIOKEY redeem condition uses `(attribute_not_exists(keyedAtCreation) OR keyedAtCreation = :false)` instead of `keyedAtCreation = :false`, so it matches what `current()` treats as legacy (flag absent or false); with the original, a pending-only item with no flag was served the legacy key on `/sync` but failed the redeem check and answered `503 busy`.
- **PR 2, L1.** `current()` and the redeem AUDIOKEY condition derive from one predicate: a family key needs `state = active` and a `keyId`; the legacy key needs no `state`, no `keyId` and `keyedAtCreation` absent or false; `disabled` is disabled; every other shape is `503 busy`. A parametrized test runs both against every shape.
- **PR 2, L2.** A redeem's `TransactWriteItems` includes META, so `/sync`'s plain `UpdateItem` on META (`_next_seq`) can be rejected with `TransactionConflictException`, which botocore does not retry. `_next_seq` retries it twice with a short jittered sleep. PR 3's admin writes to AUDIOKEY (and any other plain write to META or AUDIOKEY outside a transaction) need the same handling, because redeem's transaction holds those items too.
- **PR 3, orchestration.** The issue, resume, abort, retire-previous, status and reconcile workflows live in `mwp/keyadmin.py` (injectable services, so tests run against moto and `FakeEdgeKeys`); `admin.py` only parses and prints. `family-create` is `Auth.create_family(keyed=True)` (META and AUDIOKEY in one transaction) followed by the issue, and prints no code unless the key is live; if the issue stops, the error names the family and `RESUME=1`.
- **PR 3, small additions to the design.** (a) After the KVS put and again when promote fails, issue deletes its own name only if the item does not now hold that id as the current `keyId`: a concurrent RESUME that already promoted it owns the name. (b) ABORT that loses the claim to a promote (the claim's condition fails because the id is already current) deletes nothing and reports that the issue was promoted before it could be aborted (see the M1 note below). (c) The family AUDIOKEY redeem condition also requires `attribute_exists(audioKey)`, so it agrees with `current()` on a family key without a key value. (d) Probe errors during the HEAD poll are retried until the timeout and reported by class name; only a crash (a `BaseException`) leaves the issue for RESUME or ABORT. (e) `family-audio-status` fails only for a device of a **keyed** family that lacks its current key: a family still on the shared key is reported as `legacy`, not failed. (f) `KvsEdgeKeys` refuses any name that is not `k-<64 hex>`, so this CLI can never touch the Terraform-owned `audio-key` entry.
- **PR 3, not included.** `audio-legacy-retire-check` (it gates PR 7) and `family-disable` (PR 4).
- **PR 3, local CDN.** The local CDN accepts the legacy key or any key whose `key_id` is the `keyId` or `previousKeyId` of an AUDIOKEY item with `state = active` (a scan, cached for 2 s): the same hash lookup as `function.js`, so a rotated key keeps playing until retired. A pending, disabled or never-issued key is refused, as it would be at the edge. The function-harness snapshot test over `FakeEdgeKeys` contents is PR 4's.
- **PR 3, Lambda code changes too, and needs a deploy.** PR 3 is not operator-side only: `audiokeys.py` and `auth.py` change (n1 presence test for `keyId`, n2 active-without-`audioKey` is busy, n3 spent-code check before the final busy, and `attribute_exists(audioKey)` in the family redeem condition), as does `repo.py` (`retry_on_conflict`). All of it is backward compatible with the PR 2 Lambda that is live: for every item shape PR 2 writes or reads the answers are the same, and the new branches only handle shapes (empty or NULL `keyId`, a missing `audioKey`) that nothing writes. It still needs a Lambda deploy, then a digest check that the deployed code is this PR's, before it is relied on. The operator step (the first `family-audio-key`) does not depend on it.
- **PR 3, ABORT claims in DynamoDB first (review M1).** The order is: conditional `REMOVE pendingKey, pendingKeyId` on `pendingKeyId = :id` (the id stays in `liveKeyIds`), then the KVS delete, then forget the id and delete the item if it is exactly what step 1 created. A promote after the claim fails its own condition, so a promoted key can never be left without its name; a stop after the claim leaves a tracked dead id. This replaces the design's "delete the KVS name first". Reconcile reports such ids as **stale** (tracked, but not the current, previous or pending id) and `CLEAN_STALE=1` deletes their names and forgets them, after a consistent re-check of each. Reconcile also counts `k-` names that are not a hash as **foreign** and never deletes them, and `status` and `reconcile` exit non-zero while an issue is pending.
