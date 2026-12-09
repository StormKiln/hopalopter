# MagicWoodsPlayer Plan 2 — Backend & Content Pipeline Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A tested Python sync service (pairing, device tokens, LWW sync over DynamoDB), a content pipeline that turns a folder of audio + metadata into `catalog.json` and uploads it, and modular Terraform for S3/CloudFront audio hosting and the sync API — all verifiable locally without AWS credentials (moto + `terraform validate`).

**Architecture:** One Python package `backend/` (`mwp_sync` Lambda handler + `mwp_admin` CLI + `mwp_content` pipeline) sharing a `wire` module that mirrors `docs/sync-wire-contract.md`. DynamoDB single table; LWW enforced by conditional writes on a sortable `lww` string. Terraform: `infra/modules/{audio-bucket,audio-cdn,sync-api}` composed by `infra/envs/prod`.

**Tech Stack:** Python 3.13, uv, boto3, mutagen, PyYAML, pytest, moto[dynamodb,s3,ssm], ruff; Terraform ≥ 1.9, AWS provider ~> 6.0.

**Spec:** `docs/superpowers/specs/2026-12-07-magicwoodsplayer-design.md` (§3, §5–§8, §11) and the wire contract `docs/sync-wire-contract.md` (binding for Tasks 1–4).

## Global Constraints

- Wire format exactly per `docs/sync-wire-contract.md`: envelope `{"type","data"}`, camelCase, dates `YYYY-MM-DDTHH:MM:SS.mmmZ`, lowercase UUIDs.
- Backend parses wire dates to **integer milliseconds directly from the string** (no float), and always emits 3 fractional digits + `Z`.
- LWW: later ms wins; equal ms → greater `deviceId` (byte-wise); full tie → existing stays. Encoded as `lww = f"{ms:015d}#{deviceId}"`, compared as strings.
- Listen events idempotent by `id`.
- `deviceId` is server-issued: `str(uuid4())` (lowercase). Device tokens: 32 random bytes, urlsafe base64; stored only as SHA-256 hex.
- Pairing code: 6 chars from `ABCDEFGHJKMNPQRSTUVWXYZ23456789`, single use, expires after **10 minutes**.
- `/sync` accepts at most **500** ops per request; returns at most **500** changes per page with `hasMore`.
- Audio key: random 32-char urlsafe string; stored in SSM SecureString `/mwp/audio-key` and CloudFront KeyValueStore key `audio-key`; devices receive it on pairing.
- Change-feed ordering: seqs are allocated before the conditional put, so concurrent writers could commit out of seq order and a reader could skip a lower seq. The sync Lambda therefore runs with **reserved concurrency 1** (family-scale traffic; clients retry 429 with backoff) — this is what makes `changes_since` gap-safe. [plan call]
- No tenant/family names in AWS resource names: prefix `mwp-`.
- No secrets in git. Every repeatable command is a Makefile target.
- AWS account is not available yet: nothing in this plan runs `terraform apply` or touches real AWS.

## Review Focus

1. Two devices sync the same progress key with equal ms → both end with the greater deviceId's value regardless of arrival order. → Task 2.
2. A replayed `/sync` batch (client retry after timeout) changes nothing and assigns no new change seqs for no-op writes. → Task 2.
3. Expired, already-used, or wrong-case pairing code → rejected; lowercase input normalised to upper. → Task 3.
4. Revoked device token → 401 on every endpoint. → Task 4.
5. Audio filename with odd characters (`11 A Rabid, Meat-Eating Brontosaurus Rex!.m4a`) → stable slug id, correct number parse, URL-safe `audioPath`. → Task 6.

## File Structure

```
backend/pyproject.toml                     # uv project: package mwp (src layout)
backend/src/mwp/wire.py                    # ops parse/serialize, ms dates, lww key
backend/src/mwp/repo.py                    # DynamoDB table access: apply_op, changes_since, counters
backend/src/mwp/auth.py                    # tokens, pairing codes, families, devices
backend/src/mwp/handler.py                 # Lambda entry (API Gateway HTTP API v2 events)
backend/src/mwp/admin.py                   # CLI: family-create, pair-code, devices, revoke
backend/src/mwp/content.py                 # catalog build + sync
backend/tests/conftest.py                  # moto fixtures, table creation helper
backend/tests/test_wire.py test_repo.py test_auth.py test_handler.py test_admin.py test_content.py
backend/tests/fixtures/audio/…             # tiny generated m4a/mp3 + metadata.yaml
infra/modules/audio-bucket/{main,variables,outputs}.tf
infra/modules/audio-cdn/{main,variables,outputs}.tf + function.js
infra/modules/sync-api/{main,variables,outputs}.tf
infra/envs/prod/{main,variables,outputs,versions}.tf + backend.hcl.example
Makefile (+ backend-*, content-*, family-*, infra-*), .github/workflows/ci.yml (+ backend, infra jobs)
```

DynamoDB single table `mwp-sync` (pk, sk strings; GSI `bySeq`: pk=`gpk`, sk=`seq` number; TTL attribute `ttl`):

| Item | pk | sk | attrs |
|---|---|---|---|
| Family meta | `FAMILY#{fid}` | `META` | `changeSeq` (N), `createdAt` |
| Device | `FAMILY#{fid}` | `DEVICE#{did}` | `name`, `tokenHash`, `createdAt`, `revoked` (bool) |
| Token lookup | `TOKEN#{hash}` | `TOKEN` | `familyId`, `deviceId` |
| Pairing code | `PAIR#{code}` | `PAIR` | `familyId`, `ttl` (epoch s), `used` (bool) |
| Profile | `FAMILY#{fid}` | `PROFILE#{id}` | `op` (wire JSON string), `lww`, `gpk`=`FAMILY#{fid}`, `seq` |
| Progress | `FAMILY#{fid}` | `PROGRESS#{profileId}#{episodeId}` | same |
| State | `FAMILY#{fid}` | `STATE#{profileId}` | same |
| Listen | `FAMILY#{fid}` | `LISTEN#{id}` | `op`, `gpk`, `seq` |

---

### Task 1: Backend scaffold + wire module

**Files:** Create `backend/pyproject.toml`, `backend/src/mwp/__init__.py`, `backend/src/mwp/wire.py`, `backend/tests/test_wire.py`; Modify `Makefile`, `.github/workflows/ci.yml`

**Interfaces — Produces:**
```python
class WireError(ValueError): ...
def parse_ms(s: str) -> int                    # "2026-12-07T19:00:00.123Z" → epoch ms; also accepts no-fraction form; rejects non-Z
def format_ms(ms: int) -> str                  # always 3 digits + Z
@dataclass(frozen=True) class Op: type: Literal["profile","progress","state","listen"]; data: dict[str, Any]
def parse_op(obj: Any) -> Op                   # validates required fields/types per contract table; raises WireError
def dump_op(op: Op) -> dict                    # canonical dict (dates normalised via format_ms)
def item_key(op: Op) -> str                    # "PROFILE#id" | "PROGRESS#pid#eid" | "STATE#pid" | "LISTEN#id"
def lww_key(op: Op) -> str | None              # f"{ms:015d}#{deviceId}" for profile/progress/state; None for listen
```
Validation: `positionSec` finite and ≥ 0; UUIDs (`listen.id`, every `deviceId`) must match `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`; strings non-empty; `sortOrder` int; `deleted` bool.

- [ ] **Step 1: Failing tests** (`test_wire.py`):
```python
def test_golden_listen_roundtrip():
    s = '{"data":{"completedAt":"2026-12-07T19:00:00.000Z","deviceId":"…lowercase uuid…","episodeId":"e1","id":"…lowercase uuid…","profileId":"p1"},"type":"listen"}'
    assert json.dumps(dump_op(parse_op(json.loads(s))), sort_keys=True, separators=(",", ":")) == s
def test_parse_ms_exact_every_millisecond():  # for m in range(1000): parse_ms(f"2026-12-07T19:00:00.{m:03d}Z") % 1000 == m; format_ms(parse_ms(x)) == x
def test_parse_ms_without_fraction(): assert parse_ms("2026-12-07T19:00:00Z") % 1000 == 0
def test_rejects_offset_dates(): with pytest.raises(WireError): parse_ms("2026-12-07T19:00:00.000+01:00")
def test_rejects_nan_and_negative_position(): ...   # positionSec "NaN"/-1 → WireError
def test_rejects_uppercase_uuid_device(): ...
def test_lww_key_orders_ms_then_device():
    assert lww_key(prog(ms=1000, dev=A)) < lww_key(prog(ms=1001, dev=A)) and lww_key(prog(ms=1000, dev="0…")) < lww_key(prog(ms=1000, dev="f…"))
def test_unknown_type_rejected(): ...
```
Use the Swift golden strings from `Packages/MWPCore/Tests/MWPCoreTests/SyncOpTests.swift` (copy the exact `.listen` and `.progress` goldens) — the Python side must produce byte-identical canonical JSON.
- [ ] **Step 2:** `make backend-test` → FAIL. **Step 3:** Implement (stdlib `datetime` + manual fraction parse to int ms). **Step 4:** PASS; `make backend-lint` (`ruff check` + `ruff format --check`) clean.
- [ ] **Step 5:** Makefile: `backend-sync: cd backend && uv sync`, `backend-test: cd backend && uv run pytest -q`, `backend-lint: cd backend && uv run ruff check . && uv run ruff format --check .`. CI: new job `backend` on `ubuntu-latest` with `astral-sh/setup-uv@v6`, runs `make backend-test backend-lint`. Commit `feat(backend): wire format`.

### Task 2: Repository — LWW apply and change feed

**Files:** Create `backend/src/mwp/repo.py`, `backend/tests/conftest.py`, `backend/tests/test_repo.py`

**Interfaces — Consumes:** Task 1 `Op`, `item_key`, `lww_key`, `dump_op`.
**Produces:**
```python
TABLE_SPEC: dict                               # create_table kwargs (pk/sk, GSI bySeq on gpk/seq, PAY_PER_REQUEST); used by tests and mirrored in Terraform
class Repo:
    def __init__(self, table) -> None          # boto3 Table resource
    def create_family(self, family_id: str, now_ms: int) -> None
    def apply(self, family_id: str, op: Op) -> bool        # True if stored (won / new), False if no-op
    def changes_since(self, family_id: str, cursor: int, limit: int = 500) -> tuple[list[Op], int, bool]  # (ops ordered by seq, new_cursor, has_more)
```
`apply`: LWW types → `put_item` with `ConditionExpression="attribute_not_exists(pk) OR lww < :lww"`; listen → `attribute_not_exists(pk)`. Only on success: allocate `seq` via `update_item` `ADD changeSeq :one` on META (`ReturnValues=UPDATED_NEW`) **before** the put and write `seq`, `gpk` with the item; a failed condition wastes the seq number (gaps are fine; cursor is "greater than"). `ConditionalCheckFailedException` → return False.
`changes_since`: query GSI `bySeq` with `gpk = FAMILY#fid AND seq > :cursor`, `Limit=limit`, ascending; returns ops parsed from stored `op` JSON.

- [ ] **Step 1: Failing tests** (moto `mock_aws` fixture creating the table from `TABLE_SPEC`):
```python
def test_newer_progress_wins_older_ignored(repo): ...      # apply(new)=True, apply(old)=False, stored positionSec == new
def test_equal_ms_greater_device_wins_any_order(repo): ... # two families, opposite arrival orders → same stored value
def test_full_tie_keeps_existing(repo): ...
def test_listen_idempotent(repo): assert repo.apply(f, ev) and not repo.apply(f, ev)
def test_changes_since_pages_in_seq_order(repo): ...       # 3 ops; changes_since(f,0,limit=2) → 2 ops, has_more True; then rest
def test_noop_replay_adds_no_changes(repo): ...            # replay batch → changes_since(cursor_after_first) is empty
def test_families_isolated(repo): ...                      # op in family A not visible in changes for B
```
- [ ] **Step 2–4:** FAIL → implement → PASS, lint clean. **Step 5:** Commit `feat(backend): LWW repository and change feed`.

### Task 3: Auth — families, devices, pairing

**Files:** Create `backend/src/mwp/auth.py`, `backend/tests/test_auth.py`

**Interfaces — Consumes:** `Repo.create_family`. **Produces:**
```python
@dataclass(frozen=True) class Device: family_id: str; device_id: str; name: str
@dataclass(frozen=True) class Pairing: device_id: str; token: str; family_id: str
class Auth:
    def __init__(self, table, clock: Callable[[], int] = now_ms, rng: secrets.SystemRandom | None = None)
    def create_family(self) -> str                                  # new family id (uuid4), META item
    def create_pairing_code(self, family_id: str) -> tuple[str, int]  # (code, expires_at_ms); retries on collision
    def redeem(self, code: str, device_name: str) -> Pairing        # raises AuthError("invalid_code")
    def authenticate(self, token: str) -> Device                    # raises AuthError("unauthorized") if unknown/revoked
    def list_devices(self, family_id: str) -> list[dict]
    def revoke(self, family_id: str, device_id: str) -> None
class AuthError(Exception): code: str
```
Redeem marks the code used with a conditional update (`used = false AND ttl > now`), normalises input (`strip().upper()`), stores device + token lookup. `device_name` trimmed, 1–40 chars.

- [ ] **Step 1: Failing tests:** code alphabet/length; redeem happy path returns lowercase uuid device id and a token that authenticates; second redeem of same code fails; expired code (clock advanced 10 min + 1 ms) fails; lowercase/whitespace code input accepted; revoked device → `authenticate` raises; token stored only as hash (scan table: raw token string absent).
- [ ] **Step 2–4:** FAIL → implement → PASS. **Step 5:** Commit `feat(backend): pairing and device tokens`.

### Task 4: Lambda handler

**Files:** Create `backend/src/mwp/handler.py`, `backend/tests/test_handler.py`

**Interfaces — Consumes:** `Repo`, `Auth`, `parse_op`, `dump_op`. Env vars: `TABLE_NAME`, `AUDIO_KEY_PARAM`.
**Produces:** `def handler(event: dict, context: object) -> dict` for API Gateway HTTP API payload v2.0. Routes:
- `POST /pair/redeem` `{"code","deviceName"}` → 200 `{"familyId","deviceId","token","audioKey"}`; 400 `invalid_code`.
- `POST /pair/codes` (Bearer) → 200 `{"code","expiresAt"}` (expiresAt wire date).
- `POST /sync` (Bearer) `{"ops":[…≤500], "cursor": int}` → 200 `{"applied": int, "changes":[…], "cursor": int, "hasMore": bool}`. Ops whose `deviceId` ≠ the caller's device id are rejected 400 `device_mismatch` (a device may only author its own writes). Invalid op → 400 `invalid_op` with index; whole batch rejected before any write.
- Errors: 401 `unauthorized` (missing/unknown/revoked token), 404, 405, 413 `too_many_ops`; JSON body `{"error": code}`. Audio key read once per cold start from SSM (`with_decryption=True`).

- [ ] **Step 1: Failing tests** with moto (table + SSM param) and synthetic v2 events: full pair→sync round trip between two devices (device A pushes progress; device B's sync returns it); revoked token → 401 on `/sync` and `/pair/codes`; 501 ops → 413; batch with one invalid op writes nothing; device_mismatch → 400; retry of identical batch → `applied == 0`.
- [ ] **Step 2–4:** FAIL → implement → PASS. **Step 5:** Commit `feat(backend): sync API handler`.

### Task 5: Admin CLI + make targets

**Files:** Create `backend/src/mwp/admin.py`, `backend/tests/test_admin.py`; Modify `Makefile`, `backend/pyproject.toml` (script `mwp-admin`)

**Produces:** `mwp-admin family-create` (prints family id + a pairing code + a terminal QR of `mwp://pair?code=XXXXXX` using `segno` if installed else plain text — add `segno` dependency), `pair-code --family ID`, `devices --family ID`, `revoke --family ID --device ID`. Reads `MWP_TABLE` (default `mwp-sync`) and standard AWS env/profile. Make targets `family-create`, `family-pair-code FAMILY=`, `family-devices FAMILY=`, `family-revoke FAMILY= DEVICE=` calling `cd backend && uv run mwp-admin …`.

- [ ] **Step 1:** Failing tests invoking `admin.main([...])` under moto: family-create output contains a 6-char code that redeems; devices lists the redeemed device; revoke then authenticate fails.
- [ ] **Step 2–4:** FAIL → implement → PASS. **Step 5:** Commit `feat(backend): admin CLI`.

### Task 6: Content pipeline

**Files:** Create `backend/src/mwp/content.py`, `backend/tests/test_content.py`, `backend/tests/fixtures/audio/` (generated), `content/metadata.example.yaml`, `content/README.md`; Modify `Makefile`, `.gitignore` (ignore `content/**` except the example + README)

**Interfaces — Produces:**
```python
def build_catalog(content_dir: Path, version: int) -> dict      # Catalog JSON matching MWPCore `Catalog` (Swift field names)
def slugify(s: str) -> str                                      # lowercase ascii, non-alnum → "-", collapsed, trimmed
def parse_filename(name: str) -> tuple[int, str]                # "11 A Rabid, Meat-Eating Brontosaurus Rex!.m4a" → (11, "A Rabid, Meat-Eating Brontosaurus Rex!")
def sync_content(content_dir: Path, bucket: str, s3, cloudfront=None, distribution_id: str | None = None) -> list[str]  # uploads changed files; returns keys uploaded
```
Layout: `content/<collection-slug>/season-<NN>/<audio files>` plus `content/metadata.yaml`:
```yaml
collections:
  - id: legends
    title: Legends of Magic Woods
    subtitle: …            # optional
    description: …         # optional
    artwork: art/legends.jpg   # optional, relative to content/
    seasons:
      - number: 1
        title: Season 1    # optional, default "Season N"
        description: …
        artwork: …
        episodes:          # optional per-episode overrides keyed by number
          1: { title: …, description: …, artwork: … }
```
IDs: collection `id`; season `{cid}-s{N}`; episode `{cid}-s{N}-e{NN}` (two digits). `audioPath` = `audio/{cid}/s{N}/{NN}-{slug(title)}.{ext}`. `durationSec` via mutagen (`MP4`/`MP3`), `sizeBytes`, `sha256`, `format` from extension (`m4a`|`mp3`, anything else → error). Season `sizeBytes` = sum. Orders = numbers. Errors (raise `ContentError` listing all problems): duplicate episode numbers, unparseable filename, season folder without metadata entry, unsupported extension. `sync_content` compares local sha256 with S3 object metadata `sha256` and uploads only changed audio/art, always uploads `catalog.json` last with `Cache-Control: no-cache`, and creates a CloudFront invalidation for `/catalog.json` when a client is given. Make: `content-build` (writes `content/catalog.json`, version = unix time), `content-sync` (requires `MWP_BUCKET`, optional `MWP_DISTRIBUTION`).

- [ ] **Step 1:** Generate fixtures once with a committed script `backend/tests/fixtures/make_audio.sh` using macOS `afconvert` (1 s of silence → `.m4a` and `.mp3`; if `afconvert` cannot write mp3, commit a tiny public-domain-free silent MP3 generated by Python `wave`→ skip mp3 and note it) — commit the resulting tiny files (< 20 KB each) so CI on Linux doesn't need afconvert.
- [ ] **Step 2: Failing tests:** `parse_filename` on the five Season-1 sample names incl. `"11 A Rabid, Meat-Eating Brontosaurus Rex!.m4a"` and `"6 Cookie KItten.m4a"`; build over fixture tree → ids, ordering, durations ≈ 1 s (±0.1), sha256 matches; metadata override applied; errors aggregated; `sync_content` under moto uploads 3 objects first time, only `catalog.json` second time, catalog last.
- [ ] **Step 3–4:** FAIL → implement → PASS. **Step 5:** Commit `feat(content): catalog build and sync`.

### Task 7: Terraform modules + env

**Files:** Create everything under `infra/` from the File Structure; Modify `Makefile`, `.github/workflows/ci.yml`, `.gitignore` (`infra/**/.terraform/`, `*.tfstate*`, `infra/envs/prod/backend.hcl`)

**Produces:**
- `audio-bucket`: private S3 bucket (`mwp-audio-<random suffix>`), BucketOwnerEnforced, all public access blocked, SSE-S3, CORS GET for Cast receivers (`*` origins, GET/HEAD, `Range` header). Outputs `bucket_name`, `bucket_arn`, `bucket_regional_domain_name`.
- `audio-cdn`: CloudFront distribution with OAC to the bucket, bucket policy granting the distribution, viewer-request CloudFront Function (`function.js`, runtime `cloudfront-js-2.0`) that allows the request only when query `k` equals KVS key `audio-key` (else 403); `catalog.json` cache behaviour with short TTL (60 s); default behaviour caches with query string `k` excluded from the cache key; KeyValueStore + `aws_cloudfrontkeyvaluestore_key` holding the audio key. Inputs `bucket_*`, `audio_key` (sensitive). Outputs `domain_name`, `distribution_id`.
- `sync-api`: DynamoDB table matching `TABLE_SPEC` (+ TTL on `ttl`, PITR on), Lambda (python3.13, arm64, zip from `archive_file` over `backend/src` + vendored deps built by `make backend-package` into `backend/dist/`), IAM least privilege (table + GSI, `ssm:GetParameter` on the one param, `kms:Decrypt` via alias/aws/ssm, logs), `reserved_concurrent_executions = 1` (see Global Constraints), HTTP API with routes `POST /pair/redeem`, `POST /pair/codes`, `POST /sync`, throttling (burst 20, rate 10), CloudWatch log groups 30-day retention. Outputs `api_url`, `table_name`.
- `envs/prod`: `random_password` audio key (32, no special) → SSM SecureString `/mwp/audio-key` + `audio-cdn`; composes all modules; `versions.tf` pins Terraform ≥ 1.9, aws ~> 6.0, random, archive; S3 backend with partial config (`backend.hcl.example` documents bucket/key/region/use_lockfile).
- Make: `infra-fmt`, `infra-validate` (`terraform fmt -check -recursive infra && terraform -chdir=infra/envs/prod init -backend=false && terraform -chdir=infra/envs/prod validate`), `infra-plan` / `infra-apply` (require `AWS_PROFILE` and `infra/envs/prod/backend.hcl`; fail fast with a clear message otherwise), `backend-package`.
- CloudFront Function unit test: `infra/modules/audio-cdn/function.test.mjs` run with `node --test` (mock the `cloudfront` KVS import) — allowed key passes, missing/wrong key → 403; Make `infra-test`.

- [ ] **Step 1:** Write the function test first; run `make infra-test` → FAIL. **Step 2:** Implement `function.js` → PASS.
- [ ] **Step 3:** Write modules + env; `make infra-validate` → PASS (no AWS creds needed). `make backend-package` produces `backend/dist/lambda.zip` contents dir.
- [ ] **Step 4:** CI job `infra` (ubuntu, `hashicorp/setup-terraform@v3`, Node 22) runs `make infra-validate infra-test`. **Step 5:** Commit `feat(infra): S3/CloudFront audio and sync API modules`.

---

**Done when:** `make backend-test backend-lint infra-validate infra-test` pass locally and in CI on a PR, merged to `main`. Deployment (`infra-apply`, `family-create`, `content-sync`) happens once AWS credentials arrive.
