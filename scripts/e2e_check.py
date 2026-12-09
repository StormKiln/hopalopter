"""Checks the server state after the end-to-end device-1 test (called by e2e-local.sh).

usage: e2e_check.py <dump.json> <backend.log>
"""

import json
import re
import sys

dump = json.load(open(sys.argv[1]))
log = open(sys.argv[2]).read()
problems: list[str] = []


def items(prefix: str) -> list[dict]:
    """The decoded ops stored under `sk` prefix (`op` is a JSON string holding {type, data})."""
    return [json.loads(i["op"]) for i in dump if str(i["sk"]).startswith(prefix)]


names = sorted(p["data"]["name"] for p in items("PROFILE#") if not p["data"].get("deleted"))
if names != ["Ivy", "Theo"]:
    problems.append(f"profiles are {names}, expected Ivy and Theo")

progress = items("PROGRESS#")
if not any(
    pr["data"]["episodeId"] == "tests-s1-e02" and pr["data"]["positionSec"] > 0 for pr in progress
):
    problems.append("no progress for tests-s1-e02 reached the server")

states = {s["data"]["lastEpisodeId"] for s in items("STATE#")}
if states != {"tests-s1-e02"}:
    problems.append(f"Continue story on the server is {sorted(states)}, expected tests-s1-e02")

# The device that paired is the family's only device; its server id stamps device 1's writes.
devices = [i for i in dump if str(i["sk"]).startswith("DEVICE#")]
device_ids = {str(d["sk"]).split("#", 1)[1] for d in devices}
if len(device_ids) != 1:
    problems.append(f"expected one paired device, found {sorted(device_ids)}")
listens = items("LISTEN#")
if not any(
    lst["data"]["episodeId"] == "tests-s1-e03" and lst["data"]["deviceId"] in device_ids
    for lst in listens
):
    problems.append(f"no pre-existing listen carrying the server device id: {listens}")

# CDN: an audio request with the key succeeded (the access log has no query string).
if not re.search(r"^GET /audio/\S+\.m4a -> (200|206)$", log, re.M):
    problems.append("no successful CDN audio request in the backend log")
if re.search(r"[?&;]k=(?!<redacted>)", log):
    problems.append("the audio key leaked into the backend log")

if problems:
    print("server check FAILED:\n  " + "\n  ".join(problems), file=sys.stderr)
    sys.exit(1)
print(f"server check ok: profiles {names}, {len(progress)} progress, {len(listens)} listen(s)")
