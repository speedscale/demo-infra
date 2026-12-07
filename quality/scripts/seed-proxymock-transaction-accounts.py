#!/usr/bin/env python3
"""Build the synthetic account fixture for recorded transaction writes."""

import base64
import json
from pathlib import Path
import re
import sys
import time
from urllib.parse import urlsplit


TRANSACTION_WRITES = {"create", "deposit", "withdraw", "transfer"}
AUTHORIZATION = re.compile(r"^Authorization:\s*Bearer ([\w.-]+)$", re.MULTILINE | re.IGNORECASE)
JSON_BODY = re.compile(r"^\x60\x60\x60json\n(.*?)\n\x60\x60\x60$", re.MULTILINE | re.DOTALL)
POST = re.compile(r"^POST ([^\s]+) HTTP/", re.MULTILINE)
SUCCESS = re.compile(r"^HTTP/\S+ 2\d\d\b", re.MULTILINE)
MAX_ID = 2**63 - 1


def positive_id(value):
    if isinstance(value, str) and value.isascii() and value.isdecimal():
        value = int(value)
    if type(value) is not int or not 0 < value <= MAX_ID:
        raise ValueError("Expected a positive PostgreSQL bigint ID")
    return value


def transaction_accounts(snapshot_dir, now):
    owners = {}
    for path in sorted(snapshot_dir.rglob("*.md")):
        request, _, response = path.read_text(encoding="utf-8", errors="replace").partition("### RESPONSE ###")
        post = POST.search(request)
        if not post or not SUCCESS.search(response):
            continue
        url = urlsplit(post[1])
        if url.hostname != "banking-transactions" or url.path.removeprefix("/api/transactions/") not in TRANSACTION_WRITES:
            continue
        auth = AUTHORIZATION.search(request)
        body = JSON_BODY.search(request)
        if not auth or not body:
            raise ValueError("Recorded transaction write has no refreshed JWT or JSON body")
        parts = auth[1].split(".")
        if len(parts) != 3:
            raise ValueError("Malformed JWT in transaction fixture")
        payload = parts[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        if type(claims.get("exp")) is not int or claims["exp"] <= now:
            raise ValueError("Recorded transaction JWT was not refreshed")
        owner = positive_id(claims.get("userId"))
        fields = json.loads(body[1])
        if url.path.endswith("/transfer"):
            ids = (positive_id(fields.get("fromAccountId")), positive_id(fields.get("toAccountId")))
        else:
            ids = (positive_id(fields.get("accountId")),)
        for account in ids:
            if owners.setdefault(account, owner) != owner:
                raise ValueError(f"Recorded account {account} has conflicting owners")
    if not owners:
        raise ValueError("No successful recorded transaction writes found")
    return owners


def fixture_sql(owners):
    rows = "\n".join(f"{account}\t{owner}" for account, owner in sorted(owners.items()))
    return f"""BEGIN;
CREATE TEMP TABLE replay_accounts (account_id bigint PRIMARY KEY, owner_id bigint NOT NULL);
COPY replay_accounts FROM STDIN;
{rows}
\\.
INSERT INTO accounts_service.accounts (id, user_id, account_number, balance, account_type)
SELECT seed.account_id, seed.owner_id, 'CI' || to_hex(seed.account_id), 100000.00, 'CHECKING'
FROM replay_accounts seed JOIN user_service.users users ON users.id = seed.owner_id
ON CONFLICT (id) DO NOTHING;
DO $fixture$
BEGIN
    IF EXISTS (
        SELECT 1 FROM replay_accounts seed
        LEFT JOIN accounts_service.accounts account ON account.id = seed.account_id
        LEFT JOIN user_service.users users ON users.id = seed.owner_id
        WHERE users.id IS NULL OR account.user_id IS DISTINCT FROM seed.owner_id
    ) THEN
        RAISE EXCEPTION 'Transaction replay account fixture has a missing user or conflicting account owner';
    END IF;
END
$fixture$;
COMMIT;
"""


if __name__ == "__main__":
    try:
        accounts = transaction_accounts(Path(sys.argv[1]), time.time())
    except (ValueError, KeyError, TypeError, OSError) as error:
        sys.exit(f"Cannot build transaction replay fixture: {error}")
    print(f"Seeding {len(accounts)} synthetic transaction accounts", file=sys.stderr)
    print(fixture_sql(accounts), end="")
