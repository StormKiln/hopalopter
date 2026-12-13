"""DynamoDB repository: LWW apply and per-family change feed.

The feed is gap-safe because of two things together. Writers are serialized (the sync Lambda has
reserved concurrency 1), so seq numbers become visible in commit order. Readers query a LOCAL
secondary index with ConsistentRead, unlike a GSI, which is eventually consistent and could
expose seq 5 before seq 4 and let a client skip 4 permanently. Seq gaps from lost LWW
conditions are harmless: the cursor means "seq greater than".
"""

from __future__ import annotations

import json
import random
import time
from typing import Any

from boto3.dynamodb.conditions import Key
from botocore.exceptions import ClientError

from mwp.wire import Op, dump_op, item_key, lww_key, parse_op

TABLE_NAME = "mwp-sync"

TABLE_SPEC: dict[str, Any] = {
    "TableName": TABLE_NAME,
    "BillingMode": "PAY_PER_REQUEST",
    "AttributeDefinitions": [
        {"AttributeName": "pk", "AttributeType": "S"},
        {"AttributeName": "sk", "AttributeType": "S"},
        {"AttributeName": "seq", "AttributeType": "N"},
    ],
    "KeySchema": [
        {"AttributeName": "pk", "KeyType": "HASH"},
        {"AttributeName": "sk", "KeyType": "RANGE"},
    ],
    "LocalSecondaryIndexes": [
        {
            "IndexName": "bySeq",
            "KeySchema": [
                {"AttributeName": "pk", "KeyType": "HASH"},
                {"AttributeName": "seq", "KeyType": "RANGE"},
            ],
            "Projection": {"ProjectionType": "ALL"},
        }
    ],
}

META_SK = "META"
_CONFLICT_RETRIES = 2


class FamilyNotFoundError(LookupError):
    """Raised when applying an op to a family that has not been created."""


def _fam_pk(family_id: str) -> str:
    return f"FAMILY#{family_id}"


def _is_condition_failure(e: ClientError) -> bool:
    return e.response["Error"]["Code"] == "ConditionalCheckFailedException"


class Repo:
    def __init__(self, table: Any) -> None:
        self._table = table

    def create_family(self, family_id: str, now_ms: int) -> None:
        """Create the family META item; a no-op if it already exists."""
        try:
            self._table.put_item(
                Item={
                    "pk": _fam_pk(family_id),
                    "sk": META_SK,
                    "changeSeq": 0,
                    "createdAt": now_ms,
                },
                ConditionExpression="attribute_not_exists(pk)",
            )
        except ClientError as e:
            if not _is_condition_failure(e):
                raise

    def _next_seq(self, family_id: str) -> int:
        # A redeem's transaction includes META, and DynamoDB rejects a plain write to an item in
        # an in-flight transaction with TransactionConflictException, which botocore does not
        # retry. Retry briefly. Any other writer of META or AUDIOKEY outside a transaction needs
        # the same.
        for attempt in range(_CONFLICT_RETRIES + 1):
            try:
                resp = self._table.update_item(
                    Key={"pk": _fam_pk(family_id), "sk": META_SK},
                    UpdateExpression="ADD changeSeq :one",
                    ConditionExpression="attribute_exists(pk)",
                    ExpressionAttributeValues={":one": 1},
                    ReturnValues="UPDATED_NEW",
                )
            except ClientError as e:
                if _is_condition_failure(e):
                    raise FamilyNotFoundError(family_id) from e
                if (
                    e.response["Error"]["Code"] == "TransactionConflictException"
                    and attempt < _CONFLICT_RETRIES
                ):
                    time.sleep(random.uniform(0.02, 0.1))
                    continue
                raise
            return int(resp["Attributes"]["changeSeq"])
        raise AssertionError("unreachable")  # pragma: no cover

    def apply(self, family_id: str, op: Op) -> bool:
        """Store op if it wins LWW (or is a new listen). Returns False for a no-op."""
        seq = self._next_seq(family_id)  # a lost condition wastes the number; gaps are fine
        pk = _fam_pk(family_id)
        item: dict[str, Any] = {
            "pk": pk,
            "sk": item_key(op),
            "op": json.dumps(dump_op(op), sort_keys=True, separators=(",", ":")),
            "seq": seq,
        }
        lww = lww_key(op)
        kwargs: dict[str, Any]
        if lww is None:
            kwargs = {"ConditionExpression": "attribute_not_exists(pk)"}
        else:
            item["lww"] = lww
            kwargs = {
                "ConditionExpression": "attribute_not_exists(pk) OR lww < :lww",
                "ExpressionAttributeValues": {":lww": lww},
            }
        try:
            self._table.put_item(Item=item, **kwargs)
        except ClientError as e:
            if _is_condition_failure(e):
                return False
            raise
        return True

    def changes_since(
        self, family_id: str, cursor: int, limit: int = 500
    ) -> tuple[list[Op], int, bool]:
        """Ops with seq > cursor in seq order: (ops, new_cursor, has_more)."""
        resp = self._table.query(
            IndexName="bySeq",
            KeyConditionExpression=Key("pk").eq(_fam_pk(family_id)) & Key("seq").gt(cursor),
            Limit=limit + 1,  # one extra row tells us whether more remain
            ScanIndexForward=True,
            ConsistentRead=True,
        )
        items = resp["Items"]
        has_more = len(items) > limit or "LastEvaluatedKey" in resp
        items = items[:limit]
        ops = [parse_op(json.loads(i["op"])) for i in items]
        new_cursor = int(items[-1]["seq"]) if items else cursor
        return ops, new_cursor, has_more
