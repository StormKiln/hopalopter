# Infrastructure

Terraform for the audio CDN (`modules/audio-bucket`, `modules/audio-cdn`) and the sync API
(`modules/sync-api`), composed by `envs/prod`. Every AWS name starts with `mwp-`; resources are
tagged `Project = mwp`.

## Prerequisites

- Terraform >= 1.9, the AWS CLI, `uv`, and an `AWS_PROFILE` with admin rights in the target account.
- **Lambda concurrency quota of at least 101.** The `mwp-sync` Lambda reserves 1 concurrent
  execution (the change feed relies on serialized writers), and AWS keeps 10 unreserved, so
  new accounts with the default quota of 10 cannot deploy it. The guard requires **101**, not
  11: a quota of exactly 11 sits on the unreserved-floor boundary and AWS has been seen to
  reject it, so ask for a real increase. Check with
  `aws lambda get-account-settings --query AccountLimit.ConcurrentExecutions`; if it is below 101,
  request an increase in Service Quotas > AWS Lambda > Concurrent executions (1000 is the usual
  default) and wait for approval. `make infra-plan` / `infra-apply` check this and stop early
  (a non-numeric answer also fails closed).
- An S3 bucket for Terraform state (one-off, outside this config):

  ```sh
  aws s3api create-bucket --bucket <state-bucket> --region us-east-1
  aws s3api put-bucket-versioning --bucket <state-bucket> --versioning-configuration Status=Enabled
  aws s3api put-public-access-block --bucket <state-bucket> --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  ```

  State contains the audio key, so keep this bucket private and encrypted.

## Deploy

All AWS commands run in `us-east-1`: the Makefile exports `AWS_REGION` and
`AWS_DEFAULT_REGION` (override with `make AWS_REGION=<region> ...`), and the state bucket and
`backend.hcl` must be in the same region. Prefix every AWS-touching command with `AWS_PROFILE`.

1. `make config-pull` writes `infra/envs/prod/backend.hcl` (gitignored) from the `MWP_TFSTATE_BUCKET`
   Actions variable (see "Deployment variables" in [docs/release.md](../docs/release.md)); or
   `cp infra/envs/prod/backend.hcl.example infra/envs/prod/backend.hcl` and set the bucket by hand.
2. `AWS_PROFILE=<profile> make infra-plan`, review, then `AWS_PROFILE=<profile> make infra-apply`.
   Both build the Lambda bundle first (`make backend-package`).
   `AWS_PROFILE=<profile> make infra-output` prints the outputs.
3. Prepare content: `content/metadata.yaml` must exist (copy `content/metadata.example.yaml`
   and edit it; see `content/README.md`), then
   `AWS_PROFILE=<profile> make content-sync` (`MWP_BUCKET` and `MWP_DISTRIBUTION` default to the
   Actions variables of the same name; pass `MWP_BUCKET=<bucket_name>
   MWP_DISTRIBUTION=<distribution_id>` to override).
4. Create the family: `AWS_PROFILE=<profile> make family-create` (it issues the family's own
   audio key first; see "Issuing and rotating a family's key"). **Save the Family ID it
   prints**: you need it for further pairing codes (`make family-pair-code FAMILY=<id>`).
   If you lose it, `AWS_PROFILE=<profile> make family-families` lists every family id with its
   creation time and device count (it scans the table for META items, which is fine at family
   scale).
5. Pair the first device: scan the printed QR (or open the `mwp://pair?...` URL) on the
   iPhone/iPad and name the device. The URL carries the pairing code and the sync API URL; the
   app learns the CDN origin and audio key from the redeem response. Codes expire after 10
   minutes; issue another with `make family-pair-code FAMILY=<id>`.

The pairing commands embed the sync API URL (`MWP_API_URL`) in the QR. The Make targets read it
from `terraform output -raw api_url` unless you set it, falling back to the `MWP_API_URL` Actions
variable; if neither is reachable, run
e.g. `MWP_API_URL=<api_url> make family-create` (take `api_url` from `make infra-output`).
`mwp-admin family-create` and `pair-code` refuse to run without it.

**Pin the API host in the app.** The app only pairs with API hosts it is built to trust. Before
building a Release/TestFlight app, set `MWP_ALLOWED_API_HOSTS` (space-separated, exact host) to
the host of the `api_url` output, for example `abc123.execute-api.eu-west-1.amazonaws.com`.
The host is not committed: `make config-pull` writes it from the `MWP_ALLOWED_API_HOSTS` Actions
variable into the untracked `App/Config/Local.xcconfig` as `MWP_ALLOWED_API_HOSTS[config=Release]`
(Local is included last by Debug and Release; the Release-only condition keeps Debug's loopback
hosts). Left empty, the app refuses every pairing link. Debug builds also allow
`127.0.0.1` and `localhost` (add more with `MWP_EXTRA_ALLOWED_API_HOSTS`).

- Check it with `make app-build-release RELEASE_REQUIRE_HOSTS=1`: it fails if the built app's
  host list is empty. Use this on the TestFlight path; the default (off) lets CI build without
  an API host.
- The host in the pairing link (`MWP_API_URL` given to `make family-create` /
  `family-pair-code`) must be exactly one of the allowlisted hosts, or the app refuses the link.
  Set `MWP_ALLOWED_API_HOSTS` in your shell too and `mwp-admin` warns when the two disagree:
  `MWP_ALLOWED_API_HOSTS=<host> make family-pair-code FAMILY=<id>`.

## Rotating the audio key

```sh
AWS_PROFILE=<profile> terraform -chdir=infra/envs/prod apply -replace=random_password.audio_key
```

This regenerates the key, updates the SSM parameter and the CloudFront key value store.
The Lambda caches the key for up to 5 minutes; devices receive the new key as `audioKey` on
their next `/sync`. CloudFront KeyValueStore changes take a short while to propagate, so
expect brief 403s on media requests until both the edge and the device have the new key.

`make infra-validate infra-test` run offline (no credentials) and in CI; `make infra-lint` checks
the CDN check scripts below (CI runs it with the backend job), and `make backend-test` covers their
tests and the Terraform wiring checks (`backend/tests/test_infra_parity.py`).

## The viewer function, per-family keys, and how to check them

`modules/audio-cdn/function.js` accepts a `k` in two forms:

- **Per-family key** (new): the key store holds the entry `k-<sha256 hex of the key>` with the value
  `1`; the function hashes `k` and asks `exists()`. The store holds hashes, never keys. Only the
  admin CLI writes these entries (see "Issuing and rotating a family's key" below); until a
  family is issued a key, it keeps using the legacy entry.
- **Legacy**: the shared key under `audio-key`, compared in constant time, exactly as before.
  Every device paired so far sends it, so this PR does not change what any existing device sees.

A `k` that is not 16 to 128 characters of `A-Za-z0-9_-` gets a 403 without any store read. If the
hashed lookup fails for any reason (the store errors, or `require('crypto')` is unavailable in the
runtime), the function falls through to the legacy key, and to 403 if that fails too: it never
fails open.

**Do not manage the serving store with `aws_cloudfrontkeyvaluestore_keys_exclusive`.** It makes
the keys in the configuration the only keys the store may hold, so the next apply would delete
every per-family entry the admin tooling wrote. `test_infra_parity.py` fails if it appears anywhere
under `infra/`. Single `aws_cloudfrontkeyvaluestore_key` resources are fine.

### Issuing and rotating a family's key

The admin CLI is the only writer of the key store. It needs the operator's AWS profile with:

- `cloudfront-keyvaluestore:{DescribeKeyValueStore,PutKey,DeleteKey,ListKeys}` on the serving store;
- `cloudfront:DescribeKeyValueStore` and `cloudfront:ListDistributions`, to find the store and the
  distribution by name;
- `dynamodb:{GetItem,Query,Scan,PutItem,UpdateItem,DeleteItem}` on the sync table. `family-create`
  writes META and AUDIOKEY with one `TransactWriteItems`; IAM has no separate action for it, it is
  authorised by the `PutItem` on each item it writes (inferred from the DynamoDB documentation, not
  tested against real IAM);
- `awscrt` (a dev dependency: `make backend-sync`), because the key store needs SigV4A.

The Lambda has no rights on the store and its zip does not contain `awscrt`. Nothing below prints a
key, key id, store name, host or ARN: only family ids, device ids, counts and statuses. An AWS error
is reported as its class and error code only, because its message can carry an account id or a role
ARN.

| Command | Does |
|---|---|
| `AWS_PROFILE=<p> make family-audio-key FAMILY=<id>` | Issues the family's key, or rotates it. Records the intent in DynamoDB, puts `k-<hash>` in the store, polls the CDN with the new key until it answers 200 (up to 10 minutes), waits `SETTLE` seconds (default 60) for the other edges if the family has devices, then promotes. Devices take the key on their next sync. |
| `... FAMILY=<id> RESUME=1` / `ABORT=1` | Finish or undo an interrupted issue. The family keeps being served what it was served before, either way. **Never run `ABORT=1` while another issue or `RESUME` run for that family may still be alive** (another terminal, a laptop that went to sleep): ABORT claims the pending key in DynamoDB first, so the other run's promote fails and it deletes its own name, but two operators on one family is still a mistake. Only `=1` turns these on. |
| `make family-audio-status [FAMILY=<id>]` | Per family: state and tracked ids. Per device: which key it has (`current`, `previous`, `legacy` or `none`, where a key counts only after a later sync). Then the reconcile check. Exits non-zero while an issue is pending, if a family has no live key where it should, if a device of a keyed family lacks its current key, or if reconcile finds anything. |
| `make family-audio-reconcile [DELETE_ORPHANS=1] [CLEAN_STALE=1]` | Reports: **orphans** (hashed names no family records), **foreign** (`k-` names that are not a hash: never deleted, inspect by hand), **stale** (ids a family tracks that nothing refers to: what is left after an interrupted ABORT or a discarded issue) and **missing** (a current, previous or pending id absent from the store). `DELETE_ORPHANS=1` removes orphans; `CLEAN_STALE=1` deletes the stale ids' names and then forgets them. Each is re-checked with a consistent read first, a failed delete is counted and the rest go on, and both are refused while any issue is pending. Exit is non-zero unless the store is clean afterwards. |
| `make family-audio-retire-previous FAMILY=<id>` | After a rotation, once every device has the new key: deletes the previous key from the store. A second rotation is refused until this has run. |

`make family-create` now makes the family and issues its key before it prints a pairing code, so a
new family never holds the shared key. It prints the family id to stderr as soon as the family
exists; if it stops part way it says so and names the `RESUME=1` command. `make family-pair-code`
refuses a family that has no live key yet, with the same advice. **The first key issued for any family is the point of no return for rolling back the
viewer function and the Lambda read path** (see "Rolling back" below).

`make family-audio-key-local` and `family-audio-status-local` do the same against the local
harness (`make backend-local`): there is no store and no edge to wait for, and the local CDN accepts
the key of every active family straight from the local table.

### The candidate function and the test store

A function may have only one key store, so the function is tested at the edge on a second one:

| Resource | What it is |
|---|---|
| `mwp-audio-keys-test` | A test-only key store. Terraform fills it from `docs/sync-wire-fixtures/audio-key-id.json` (dummy values, committed, not secret): the dummy legacy key under `audio-key`, and `kvsName` (`k-<sha256 of the dummy family key>`) with the value `1`. |
| `mwp-audio-auth-candidate` | The same `function.js`, associated with the test store. **Attached to no distribution.** |

The serving path still has exactly one store. `backend/tests/test_infra_parity.py` reads
`modules/audio-cdn/main.tf` and fails unless every key resource fed from the fixture points at the
test store, so a dummy key cannot reach the serving store (the check has its own test showing it
fails when a key is miswired). Run `make backend-test` to run it.

### Rolling out a change to `function.js`

All commands need `AWS_PROFILE=<profile>`. `make cdn-function-test` and `make cdn-check` print
no key, id or host. **`make infra-plan`, `infra-apply` and their `-cdn-candidate` forms do**: plan
diffs show the key store id, and apply prints the outputs (API URL, distribution id, bucket).
Keep that output private: do not paste it into issues, PRs or chat.

1. `make infra-test`: the function's unit tests (no AWS).
2. `make infra-plan-cdn-candidate`, then `make infra-apply-cdn-candidate`: create or update only
   the test store, its two dummy keys and the candidate. The live function is not touched.
3. `make cdn-function-test`: runs six `TestFunction` events against the candidate, in the `LIVE`
   stage, and prints one line each:

   | Event | Expected |
   |---|---|
   | `OPTIONS` preflight | `204` |
   | no `k` | `403` |
   | a junk `k` (well shaped, in no store) | `403` |
   | a badly shaped `k` | `403` |
   | the dummy legacy key | `pass` |
   | the dummy family key | `pass` |

   Each line also shows `ComputeUtilization`; the target fails if any is 50% or more (the budget
   is in `scripts/cdn_function_test.py`). It prints only the outcome (the status the function
   answered with, or `pass`) and that number. It never prints `FunctionOutput` (it echoes the
   request, including `k`), `FunctionSummary` (it holds the store ARN, so the account id), the
   execution logs or an error message: a failed call is reported by exception class. To debug a
   failure, call the AWS CLI yourself and keep its output private.
4. Only when it passes, `make infra-plan` and `make infra-apply` for the live function.
5. `make cdn-check`: sends one `HEAD` for `catalog.json` per key to the real distribution and
   prints the four statuses: the **real legacy key** (read from SSM in the script, never printed)
   must give `200`; the **dummy legacy key**, the **dummy family key** and a random junk key must
   each give `403`. The dummy keys giving 403 proves the test store is not in the serving path. A
   function update takes a short while to reach every edge; if the real key does not give 200,
   wait a minute and run it again.

### Checking the key-store writer

`AWS_PROFILE=<profile> make kvs-writer-check` exercises the real writer (`mwp.edgekeys.KvsEdgeKeys`,
the code `mwp-admin` writes the live store with) against the **test store `mwp-audio-keys-test`
only**. Any other store name is refused before an AWS call; the live `mwp-audio-keys` is never
touched. It needs the test store to exist (`make infra-apply-cdn-candidate`), `make backend-sync`
(for `awscrt`) and the usual `AWS_PROFILE`, in `us-east-1`. It uses fresh random `k-<64 hex>` names
and removes them in a `finally`. One line per step, `ok|FAIL <step>: <outcome>`, where the outcome
is only an exception class, an AWS error code or an HTTP status (no ARN, account id, ETag, store id
or name is ever printed):

| Step | Expected |
|---|---|
| a. `put` a name | succeeds |
| b. `names()` | contains it |
| c. `delete` it | succeeds |
| d. delete it again | **reported, not judged**: what the service itself answers for a missing key (success or an error code, with its HTTP status), and that `KvsEdgeKeys.delete` treats it as success |
| e. `names()` | no longer contains it |
| f. `PutKey` of a second random name with a stale `IfMatch`, straight on the client | **reported, not judged**: the error code and HTTP status (`ConflictException` / 409 is expected; the writer's retry also treats a 412 as a conflict, and this shows which one the service sends); the name is then removed if it was written |
| g. cleanup, always | both names deleted (a missing one is fine) and absent from `names()` |

Exit status is non-zero if a, b, c, e or g does not go as listed, or if the run could not start.
The writer always writes the value `1`; the names are the random part.

If `cdn-function-test` shows the dummy legacy key passing but the dummy family key getting `403`,
the store was read (the legacy entry came from it), so `TestFunction` does read the associated store.
The cause is then the hashed path itself: most likely `require('crypto')` cannot be mixed with
`import cf from 'cloudfront'` (the function catches that and falls back to the legacy key, which is
why the legacy key still passes). Both are unproven on the real runtime. If so, the fix is
`import crypto from 'crypto'` at the top of `function.js` in place of the `require` call. That
drops the fail-safe: a runtime that rejects the import would reject the whole function, so it
must be re-run on the candidate before the live function is touched, and `function.test.mjs`
must change too (it injects `require`, not an imported `crypto`). If instead the legacy key gets
`403` as well, the store was not read: check the candidate's store association first.

### Rolling back

Until the first per-family key is issued, revert the PR and apply: the old function knows only
`audio-key`, which the store still holds. After the first per-family key exists, the old function
would refuse every family key, so fix forward: change `function.js`, test it on the candidate,
apply. The candidate and the test store can stay.

## CORS (Cast)

Google Cast receivers fetch audio and `catalog.json` from the browser, so the distribution uses
the custom response headers policy `mwp-cast-cors` on both behaviours: `Allow-Origin: *`
(no credentials), `Allow-Methods: GET, HEAD, OPTIONS`, `Allow-Headers: Range`,
`Expose-Headers: Content-Range, Content-Length, Accept-Ranges`, `Max-Age: 86400`. A response
headers policy does not answer preflights, so the viewer-request function returns the 204
preflight response itself for OPTIONS (no `k` needed, nothing forwarded to S3); GET and HEAD
still need `k`. Behaviours allow OPTIONS (cached methods stay GET/HEAD). `make backend-local`'s CDN mirrors these
headers and answers OPTIONS with 204.

## Outputs

| Output | Use |
|---|---|
| `api_url` | Sync API base URL for the app |
| `cdn_domain` | CloudFront domain for audio, artwork and `catalog.json` |
| `distribution_id` | `MWP_DISTRIBUTION` for `make content-sync` (invalidations) |
| `bucket_name` | `MWP_BUCKET` for `make content-sync` |
| `table_name` | DynamoDB table (`mwp-sync`) |

The audio key is never output; it lives in SSM SecureString `/mwp/audio-key`.
