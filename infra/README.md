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
4. Create the family: `AWS_PROFILE=<profile> make family-create`. **Save the Family ID it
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

`make infra-validate infra-test` run offline (no credentials) and in CI.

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
