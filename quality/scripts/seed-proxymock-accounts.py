#!/usr/bin/env python3
"""Build synthetic accounts for recorded banking replays."""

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
REQUEST = re.compile(r"^(GET|POST|PUT) (\S+) HTTP/", re.MULTILINE)
ACCOUNT_PATH = re.compile(r"/api/accounts/([0-9]+)(?:/balance|/export-statement)?")
SUCCESS = re.compile(r"^HTTP/\S+ 2\d\d\b", re.MULTILINE)
MAX_ID = 2**63 - 1


def positive_id(value):
    if isinstance(value, str) and value.isascii() and value.isdecimal():
        value = int(value)
    if type(value) is not int or not 0 < value <= MAX_ID:
        raise ValueError("Expected a positive PostgreSQL bigint ID")
    return value


def request_accounts(workload, method, path, request):
    if workload == "banking-accounts":
        match = ACCOUNT_PATH.fullmatch(path)
        return (positive_id(match[1]),) if match else ()
    if method != "POST" or path.removeprefix("/api/transactions/") not in TRANSACTION_WRITES:
        return ()
    body = JSON_BODY.search(request)
    if not body:
        raise ValueError("Recorded transaction write has no JSON body")
    fields = json.loads(body[1])
    if path.endswith("/transfer"):
        return (positive_id(fields.get("fromAccountId")), positive_id(fields.get("toAccountId")))
    return (positive_id(fields.get("accountId")),)


def recorded_accounts(workload, snapshot_dir, now):
    owners = {}
    for path in sorted(snapshot_dir.rglob("*.md")):
        request, _, response = path.read_text(encoding="utf-8", errors="replace").partition("### RESPONSE ###")
        line = REQUEST.search(request)
        if not line or not SUCCESS.search(response):
            continue
        url = urlsplit(line[2])
        if url.hostname != workload:
            continue
        ids = request_accounts(workload, line[1], url.path, request)
        if not ids:
            continue
        auth = AUTHORIZATION.search(request)
        if not auth:
            raise ValueError("Recorded banking request has no refreshed JWT")
        parts = auth[1].split(".")
        if len(parts) != 3:
            raise ValueError("Malformed JWT in account fixture")
        payload = parts[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        if type(claims.get("exp")) is not int or claims["exp"] <= now:
            raise ValueError("Recorded banking JWT was not refreshed")
        owner = positive_id(claims.get("userId"))
        for account in ids:
            if owners.setdefault(account, owner) != owner:
                raise ValueError(f"Recorded account {account} has conflicting owners")
    if not owners:
        raise ValueError("No successful recorded requests referencing accounts found")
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
ON CONFLICT (id) DO UPDATE SET balance = EXCLUDED.balance
WHERE accounts.user_id = EXCLUDED.user_id AND accounts.account_number = EXCLUDED.account_number;
DO $fixture$
BEGIN
    IF EXISTS (
        SELECT 1 FROM replay_accounts seed
        LEFT JOIN accounts_service.accounts account ON account.id = seed.account_id
        LEFT JOIN user_service.users users ON users.id = seed.owner_id
        WHERE users.id IS NULL OR account.user_id IS DISTINCT FROM seed.owner_id
    ) THEN
        RAISE EXCEPTION 'Replay account fixture has a missing user or conflicting account owner';
    END IF;
END
$fixture$;
COMMIT;
"""


if __name__ == "__main__":
    try:
        accounts = recorded_accounts(sys.argv[1], Path(sys.argv[2]), time.time())
    except (ValueError, KeyError, TypeError, OSError) as error:
        sys.exit(f"Cannot build replay account fixture: {error}")
    print(f"Seeding {len(accounts)} synthetic replay accounts", file=sys.stderr)
    print(fixture_sql(accounts), end="")
