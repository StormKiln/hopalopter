# Family invites (#134) and per-family audio keys (#135): design

Status: draft · 2026-12-13 · Part of epic #133

Sources checked on 2026-12-13:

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
- Still one KVS, and `k` stays out of the cache key.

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
4. **Rate limits: shared.** Invites use the existing redeem tiers, as the issue asks. The accepted residual risk in `auth.py:43-44` (global-tier lock-out) now also covers a pending invite (see Risks).

## Design

### Data model (DynamoDB `mwp-sync`; none of these items carry `seq`)

| Item | pk / sk | Attributes | Notes |
|---|---|---|---|
| META (changed) | `FAMILY#{fid}` / `META` | + `label` (string, optional), + `disabledAt` (ms, optional) | The label is only ever written here. |
| AUDIOKEY (new) | `FAMILY#{fid}` / `AUDIOKEY` | `audioKey`, `keyId` (64 hex), `createdAt`, `state` (`active`\|`disabled`), `previousKeyId` (optional) | Add `audioKey` to `_SECRET_ATTRS` in `admin.py:128`. |
| DEVICE (changed) | `FAMILY#{fid}` / `DEVICE#{did}` | + `audioKeyId`, + `audioKeyAt` (ms) | The id of the key last delivered to this device. |
| INVITE (new) | `INVITE#{sha256hex(code)}` / `INVITE` | `familyId`, `inviteId` (uuid4), `createdAt`, `expiresAtMs`, `ttl` (s, = expiry + 1 day), `used` (bool), `revoked` (bool), `usedAt`, `deviceId` | Source of truth. Expiry is enforced in conditions. |
| Invite index (new) | `FAMILY#{fid}` / `INVITE#{inviteId}` | `codeHash`, `createdAt`, `expiresAtMs`, `ttl` | Lets revoke and list query one partition, without scanning. Add `codeHash` to `_SECRET_ATTRS`. |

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
3. `TransactWriteItems`, in this order:
   1. `Update INVITE`: set `used`, `usedAt`, `deviceId`. Condition: `used = false AND revoked = false AND expiresAtMs > :now AND familyId = :fid`.
   2. `ConditionCheck META`: `attribute_exists(pk) AND attribute_not_exists(disabledAt)`.
   3. `ConditionCheck AUDIOKEY`: `state = active AND keyId = :kid`. If the family has no AUDIOKEY: `attribute_not_exists(pk)`.
   4. `Put DEVICE`, with `audioKeyId` set.
   5. `Put TOKEN`, with `attribute_not_exists(pk)`.
4. Map a cancellation by `CancellationReasons[i]`, with the index matching the order above:
   - Item 0 failed: `invite_used` if the item read in step 1 had `used`, else `invite_expired` (expired or revoked).
   - Item 1 or 2 failed: `invalid_code`. A disabled family is not disclosed.
   - Anything else: re-raise.

**PAIR path.** Unchanged, plus two things:

- The same META and AUDIOKEY `ConditionCheck`s, so codes for a disabled family are refused.
- `audioKeyId` on the new DEVICE.

Response: unchanged. `audioKey` is the family's key.

Routing on length alone is safe: a 10-character code is never a valid 6-character code. Separate error codes for used and expired invites only tell someone who already holds a real code; unknown codes stay `invalid_code`.

### Sync (`POST /sync`)

1. `authenticate`. It already reads DEVICE; extend `Device` with `audio_key_id`.
2. `key = family_keys.current(family_id)`, before any op is applied, as today.
   - AUDIOKEY `active`: its key.
   - No AUDIOKEY: the legacy key, only while `LEGACY_AUDIO_KEY_PARAM` is set. After retirement, raise; the client gets `500 internal`, and the error is logged with no ids.
   - `disabled`: unreachable in practice (every device is revoked), but `unauthorized` as defence in depth.
3. If `device.audio_key_id != key.key_id`: `UpdateItem DEVICE SET audioKeyId, audioKeyAt`, with condition `attribute_exists(pk)`. This is one write per device per key change. A failure is logged and ignored, because the delivery marker is advisory.

New module `backend/src/mwp/audiokeys.py`, the one source of truth used by both the handler and the admin CLI:

- `new_key()`
- `key_id(key)`
- `kvs_name(key_id)`
- `FamilyKeys(table, legacy: Callable[[], str] | None)` with `current(fid)`, `issue(fid)`, `disable(fid)`.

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
- Viewer-request functions run before the cache lookup, so a removed key also stops cached objects. This is inferred from CloudFront's documented event order; the disable drill below confirms it.
- `k` stays out of the cache key, so families share cached objects.

### Writing the KVS (admin only)

New module `backend/src/mwp/edgekeys.py`:

- `EdgeKeys` protocol with `put(name)`, `delete(name)`, `names()`.
- `KvsEdgeKeys` uses `boto3.client("cloudfront-keyvaluestore")`. It finds the store ARN with `cloudfront.describe_key_value_store(Name="mwp-audio-keys")`, so nothing new is output and no ARN is printed.
- Every write does `DescribeKeyValueStore` (for the ETag) and then `PutKey`/`DeleteKey` with `IfMatch`. On `ConflictException` or 412 it retries up to 5 times with jitter.
- `FakeEdgeKeys` is a dict, for tests.
- `LocalEdgeKeys` is a no-op under `MWP_LOCAL=1`; the local CDN reads AUDIOKEY items directly.

Imported only by `admin.py`, so the Lambda never loads `awscrt`.

Add `awscrt` (as `botocore[crt]`) to the `dev` dependency group. `uv run mwp-admin` installs it; `backend-package` exports with `--no-dev` (`Makefile:309`), so the Lambda zip is unchanged.

Terraform keeps owning only the legacy `audio-key` entry, through `aws_cloudfrontkeyvaluestore_key`, which manages that one key and nothing else. **Never use `aws_cloudfrontkeyvaluestore_keys_exclusive`**: it would delete every per-family entry. Add a comment in `audio-cdn/main.tf` saying so.

### Admin commands (Makefile targets; nothing secret on stdout unless noted)

| Target | Does |
|---|---|
| `family-audio-key FAMILY=` | Issue, or rotate. (1) Generate the key. (2) KVS `put(k-<new>)`. (3) If the family has devices, wait for the new key to work: poll `HEAD catalog.json?k=<new>` on our nearest edge until 200, then hold for `SETTLE` (default 120 s; see U3). (4) Write AUDIOKEY with the new key, keeping the old id in `previousKeyId`. Devices pick the key up on their next sync. |
| `family-audio-status [FAMILY=]` | Per family: keyed, legacy or disabled. Per non-revoked device: delivered key (current, previous, legacy or none) and when. Exits non-zero if any device is not on its family's current key. |
| `family-audio-retire-previous FAMILY=` | Refuses unless status is clean for the family. Then KVS `delete(k-<previousKeyId>)` and clears `previousKeyId`. |
| `audio-legacy-retire-check` | Exits 0 only if every enabled family has an active key and every non-revoked device was delivered it. It gates the retire PR. |
| `family-disable FAMILY= [YES=1]` | Asks you to type the family id unless `YES=1`. (1) META `disabledAt`, which blocks every code. (2) Revoke unused invites. (3) Revoke every device (existing `Auth.revoke`). (4) AUDIOKEY `state=disabled`. (5) KVS delete current and previous names. (6) Poll `HEAD` with the old key until 403 and print the elapsed time. Idempotent and safe to re-run. **Refuses a family that has no key of its own**: cutting off the legacy key would cut off everyone. |
| `family-invite LABEL= [DAYS=7] [OUT=~/Downloads]` | Create a family (META with `label`), issue its key (no settle needed: no devices yet), then create the invite. |
| `family-invite FAMILY= [DAYS=] [OUT=]` | Re-invite an existing, enabled family. Revokes that family's older unused invites first, so a family has at most one live invite. |
| `family-invite-revoke FAMILY= [INVITE=]` | Query the family's `INVITE#` index and set `revoked=true` (condition `used = false`) on each lookup item, or on the one named. |
| `family-families` | Adds `label`, `invite` (`pending until <date>`, `used` or `-`) and `state` columns. |

`family-create` also issues a key at creation from PR 3 on.

**Invite output.**

- Two files in `OUT`: `mwp-invite-<first 8 of inviteId>.png` (segno, error level M, scale 10) and a `.txt` beside it holding the typed code, the expiry and two lines of instructions. Both are created with mode 0600.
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
| Leaked invite image | Single-use: the real household sees `invite_used` and calls us, and we run `family-disable` and send a new invite. Revocable at any time. At most one live invite per family. |
| Table read access (backup, scan output) | Invite codes are stored only as SHA-256. A 49.5-bit code is brute-forceable offline in GPU-days, but anyone who can read the table already sees every family's audio key and device list, so hashing only guards against casual exposure. Audio keys are plain text in the table, as the shared key is in the KVS today. |
| KVS read access | Hashes of 256-bit keys only, once the legacy key is retired. |
| One family leaks its key | Only that family's key; `family-disable` cuts it off without touching anyone else. |
| Disabled family keeps access | Devices revoked (401); META `disabledAt` blocks every outstanding code; KVS entries deleted, so 403 after propagation. Downloaded files remain on the device: accepted, because sharing the audio was approved and there is no DRM. |
| Lambda compromise | The Lambda gets **no** KVS rights (W1), and its IAM is unchanged until retirement, when the SSM grants are removed. |
| Secrets in logs | Codes, keys and labels are never logged. The API access log has no body or headers (`sync-api/main.tf:187-197`). CloudFront standard logging is off (verified). The local CDN strips the query string (`localserver.py:59`). Tests assert `caplog` contains no key, code or label. |
| Privacy | No household names. Labels are non-personal and live only on DynamoDB META. KVS names do not derive from the family id. No ids in repo, issues or file names. |

## Performance and operations

**Budgets.**

- `/sync` gains 1 `GetItem` (about 5 ms) and, once per key change, 1 `UpdateItem`.
- Redeem gains 1 `GetItem` and 2 `ConditionCheck`s.
- At the edge, 1 SHA-256 and 1 KVS read. Record `ComputeUtilization` from `TestFunction` and keep it under 50%.
- KVS: 66 bytes per entry against the 5 MB store limit, room for about 75,000 keys.

**Observability.**

- `family-audio-status` for migration progress.
- `family-disable` prints the measured cut-off time.
- The Lambda logs, with no ids, when a family has no key after retirement.

**Rollout order.** See the task breakdown. Every step before retirement is additive. The function is tested on a **candidate function** first (U1, U2):

- `mwp-audio-auth-candidate`: same code and KVS association, not attached to the distribution.
- `make infra-apply-cdn-candidate`: `terraform apply -target` on that resource only.
- `make cdn-function-test FN=mwp-audio-auth-candidate`: runs `TestFunction` with OPTIONS, no `k`, a junk `k` and the legacy key. The legacy key is read in-process from SSM and never printed.
- Only after it passes, run `make infra-apply`.

**Rollback.**

- Function: revert the PR and run `infra-apply`. The legacy branch means the old and new functions both accept the legacy key.
- Lambda: revert. Families with keys would get the legacy key again, which still works until retirement.
- After retirement there is no cheap rollback for the legacy key. That is why it is last and gated.

## Test strategy

**Backend unit tests (pytest + moto, `make backend-test`).**

- `audiokeys`:
  - `new_key` shape (43 characters, the app's charset).
  - `key_id` and `kvs_name` against the shared fixture.
  - `current()` covers active, missing with legacy, missing without legacy (raises) and disabled.
  - `issue()` keeps `previousKeyId`.
- Invites:
  - Created with the hash stored and no plain code anywhere in the table (scan and grep).
  - Redeems once; the second redeem gives `invite_used`.
  - Expiry boundary (`expiresAtMs` exact) gives `invite_expired`; revoked gives `invite_expired`.
  - Malformed lengths 7-9 and 11 give `invalid_code` with no read.
  - Hyphenated and lower-case input is accepted.
  - A failure keeps the rate slot; a success refunds.
  - The global tier counts invite and pair failures together.
  - Re-invite revokes older unused invites.
  - `DAYS` outside 1..14 is refused.
  - The label is validated and stored only on META.
- Redeem against a disabled family: both 6- and 10-character codes give `invalid_code`.
- Concurrent disable: a stale AUDIOKEY `keyId` cancels the transaction.
- Sync:
  - Returns the family key.
  - Returns the legacy key for an unkeyed family.
  - Writes the delivery marker once and not on the next sync.
  - A marker write failure still returns 200.
  - A key read failure applies no ops.
- Admin, with `FakeEdgeKeys`:
  - `family-audio-key` writes KVS before DynamoDB (assert the order).
  - Status and its exit codes.
  - `retire-previous` refuses while devices lag.
  - `family-disable` steps, idempotency, and refusal for an unkeyed family.
  - `invite-revoke` by family and by invite.
  - The PNG and `.txt` are written with mode 0600 to `OUT`; `OUT` inside the repo is refused; stdout has no code.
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
  - The shared fixture's `kvsName` equals the function's computation.

**Two-family integration (pytest, one moto table, `FakeEdgeKeys`, `tests/test_two_families.py`).**

1. Family A is legacy with a device.
2. `family-invite` for B; redeem it.
3. B's `audioKey` is not the legacy key; A's sync still returns the legacy key.
4. Issue A's key; A's sync returns it, and status is clean.
5. Feed the `FakeEdgeKeys` contents into the function harness (through a JSON snapshot that the Node test reads from a temp path given by env) and check that A's key, B's key and the legacy key are allowed.
6. Disable B. B's devices get 401; B's codes and invite are refused; B's KVS name is gone, so the harness denies B and allows A.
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
  - `cdn-function-test` on the candidate, then on LIVE: 204, 403, 403, 200, and `ComputeUtilization` recorded.
  - `make cdn-check` (`HEAD catalog.json` with the legacy key from SSM, in-process): 200.
  - Play a story that is not downloaded on one existing device.
- PR 2: an existing device syncs (pull to refresh or foreground), and `family-audio-status` shows it delivered (legacy).
- Key issue for the existing family:
  - `family-audio-key FAMILY=<existing>`, then `family-audio-check FAMILY=` (HEAD with the family key): 200.
  - Each existing device foregrounds and plays.
  - Status converges over days.
- PR 4: a disable drill on a throwaway family C created through `family-invite` and paired on a simulator build. Play, then `family-disable`.
  - Record the time to 403. This answers U3.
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
- KVS reads cost $0.03 per million with 2M free per month; KVS API calls cost $1 per 1,000.
- Live: 1 KVS item; the function is on runtime 2.0; the API base has no path; CDN standard logging is off.
- Every app build since the initial commit replaces the key from `/sync`.
- segno writes PNG without Pillow.

**Inferred.**

- Viewer-request functions run before the cache, so a deleted key also blocks cached objects. The drill confirms it.
- `exists()` is billed as one read.
- Invitees on an internal TestFlight group always run the latest build.
- A lost `/sync` response can set the delivery marker before the device stored the key. The next sync redelivers, and the retire gate plus soak time absorb the gap.

**Unknown (each has a verification step).**

- **U1.** Whether `import cf from 'cloudfront'` and `require('crypto')` can be mixed in one runtime 2.0 function. AWS examples show each on its own. Verify on the candidate function; the fallback is `import crypto from 'crypto'`.
- **U2.** Whether `TestFunction` reads the associated KVS. Verify on the candidate. If it does not, rely on `cdn-check` against the distribution.
- **U3.** KVS propagation time to every edge, for both put and delete. No official number was found; third-party sources say seconds. The disable drill measures it, and `SETTLE` is tuned from that.
- **U4.** Whether moto supports `cloudfront-keyvaluestore`. The design does not depend on it (`FakeEdgeKeys`).
- **U5.** How long old TestFlight builds stay installed and unsynced. `family-audio-status` shows it. A device that never syncs blocks retirement until it is revoked.

## Task breakdown (PR order; migration-safe first)

Each PR is small, has its own tests and ships alone.

| # | PR | Files | Tests | Closes |
|---|---|---|---|---|
| 1 | **CDN accepts hashed per-family keys alongside the shared key.** Includes the candidate function, `cdn-function-test`, `cdn-check`, and the `keys_exclusive` warning comment. | `infra/modules/audio-cdn/{function.js,function.test.mjs,main.tf}`, `Makefile`, `infra/README.md`, `docs/sync-wire-fixtures/audio-key-id.json` | harness cases above | part of #135 |
| 2 | **Backend: per-family key read path with legacy fallback, and delivery markers.** Includes the META/AUDIOKEY `ConditionCheck`s on the PAIR path. | `backend/src/mwp/{audiokeys.py,handler.py,auth.py}`, `backend/tests/{test_audiokeys.py,test_handler.py,test_auth.py}`, `docs/sync-wire-contract.md` (`audioKey` per family) | `audiokeys`, sync and redeem cases | part of #135 |
| 3 | **Admin: issue, rotate and status; KVS writer; local CDN reads family keys.** Adds `awscrt` to the dev group; `family-create` issues a key. Then the **operator step**: `family-audio-key` for the existing family. | `backend/src/mwp/{edgekeys.py,admin.py,localserver.py}`, `backend/pyproject.toml`, `uv.lock`, `Makefile`, `backend/tests/{test_admin.py,test_localserver.py}` | admin and local cases | part of #135 |
| 4 | **`family-disable`**, plus the two-family integration test and the disable drill. | `admin.py`, `auth.py` (disable helpers), `tests/test_two_families.py`, `function.test.mjs` (snapshot input), `Makefile`, `docs/sync-wire-contract.md` | two-family test | **closes #135** |
| 5 | **Backend invites**: the INVITE items and redeem path, `invite_used`/`invite_expired`, `family-invite`, `family-invite-revoke`, labels in `family-families`, PNG and `.txt` output. | `auth.py`, `handler.py` (`_AUTH_STATUS`), `admin.py`, `Makefile`, `tests/{test_auth.py,test_handler.py,test_admin.py}`, `docs/sync-wire-contract.md`, `infra/README.md` | invite cases | part of #134 |
| 6 | **App: accept invites.** The 10-character link and hyphen forms, the single-host typed fallback, the invite failure messages, and `family-invite-local` with the e2e extension. It can be built alongside PR 5, but must be in a TestFlight build before an invite is handed over. | `Packages/MWPKit/Sources/MWPKit/Sync/{PairingLink,PairingFlow,SyncAPI}.swift`, their tests, `FakeSyncServer.swift`, `scripts/e2e-local.sh`, `Makefile` | kit tests, e2e-local | **closes #134** |
| 7 | **Retire the shared key.** Gated on `audio-legacy-retire-check`. Removes the legacy branch in `function.js`, `aws_cloudfrontkeyvaluestore_key.audio_key`, `random_password`, the SSM parameter, the `audio_key` variable, `AUDIO_KEY_PARAM` and the SSM/KMS IAM statements, the Lambda fallback and the local legacy path. Updates docs. | `infra/**`, `handler.py`, `audiokeys.py`, `localserver.py`, `test_infra_parity.py`, docs | parity and harness | new follow-up issue (to open) |

Why this order:

- PRs 1-3 change nothing anyone sees: no family has a key until the operator issues one.
- Per-family keys are live (PR 3) and disable works (PR 4) **before the first invite is handed over**. Family B therefore never holds the shared key, and cutting it off never means rotating keys for everyone.
- Retirement is last and needs a passing check.

## Open questions (need a human decision)

1. **Typed invite code at all?** The design keeps it (10 characters, as the issue asks) and adds the single-host typed fallback in the app. If the QR alone is enough, drop the typed form and use a 256-bit token (option E). That would also remove the app fallback.
2. **Typed fallback to the sole allowlisted host.** This changes how a fresh device behaves: a code typed with no link goes to the one built-in host. Is that acceptable?
3. **Retirement soak.** How long after the status check is clean before PR 7: 7 days, or as soon as it passes? And may we revoke a device that never syncs so it stops blocking retirement?
4. **Disabled family's downloads.** Accept that downloaded stories stay playable on a disabled family's devices (no DRM), or ask the app (#137) to delete downloads when a sync returns 401?
5. **Issue tracking.** Close #135 at PR 4 and open a follow-up issue for retirement (as proposed), or keep #135 open until PR 7?
