#!/usr/bin/env bash
# Local backend: moto (AWS stand-in) + API adapter around the Lambda handler + key-checking CDN.
# Foreground; Ctrl-C stops everything. Fake credentials are set only inside this script.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT=$PWD

# The fake credentials and loopback endpoint below must be the only AWS configuration: no
# profile, no session token, no config/credentials files, no per-service endpoint overrides.
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SESSION_TOKEN \
	AWS_ENDPOINT_URL_DYNAMODB AWS_ENDPOINT_URL_SSM AWS_IGNORE_CONFIGURED_ENDPOINT_URLS
export AWS_CONFIG_FILE=/dev/null
export AWS_SHARED_CREDENTIALS_FILE=/dev/null
export AWS_ENDPOINT_URL=http://127.0.0.1:5005
export AWS_ACCESS_KEY_ID=local
export AWS_SECRET_ACCESS_KEY=local
export AWS_DEFAULT_REGION=us-east-1
export TABLE_NAME=mwp-sync
export AUDIO_KEY_PARAM=/mwp/audio-key
export CDN_BASE=http://127.0.0.1:8788
LOCAL_AUDIO_KEY=localdevaudiokey0123456789abcdef
CDN_ROOT=${CDN_ROOT:-$ROOT/App/Resources/DevContent}

[ -d "$CDN_ROOT" ] || { echo "CDN_ROOT $CDN_ROOT is not a directory" >&2; exit 2; }
for port in 5005 8787 8788; do
	if (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null; then
		echo "port $port is already in use (is backend-local already running?)" >&2
		exit 2
	fi
done

cd backend
pids=()
cleanup() {
	trap - EXIT INT TERM
	for pid in "${pids[@]:-}"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null || true; done
	wait 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

uv run --locked moto_server -H 127.0.0.1 -p 5005 >/dev/null 2>&1 &
pids+=($!)

for _ in $(seq 1 100); do
	if curl -fs -o /dev/null http://127.0.0.1:5005/moto-api/; then break; fi
	kill -0 "${pids[0]}" 2>/dev/null || { echo "moto server exited" >&2; exit 1; }
	sleep 0.2
done
curl -fs -o /dev/null http://127.0.0.1:5005/moto-api/ || { echo "moto did not start" >&2; exit 1; }

LOCAL_AUDIO_KEY=$LOCAL_AUDIO_KEY uv run --locked python - <<'PY'
import os

import sys

import boto3

from mwp.localguard import loopback_endpoint_error
from mwp.repo import TABLE_SPEC

if (err := loopback_endpoint_error(os.environ)) is not None:
    sys.exit(f"refusing to seed: {err}")

boto3.resource("dynamodb").create_table(**TABLE_SPEC)
boto3.client("ssm").put_parameter(
    Name=os.environ["AUDIO_KEY_PARAM"], Value=os.environ["LOCAL_AUDIO_KEY"], Type="SecureString"
)
PY
echo "moto seeded: table $TABLE_NAME, $AUDIO_KEY_PARAM"

uv run --locked python -m mwp.localserver --api-port 8787 --cdn-port 8788 --cdn-root "$CDN_ROOT" &
pids+=($!)
wait "${pids[1]}"
