import base64
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "seed-proxymock-accounts.py"
SPEC = importlib.util.spec_from_file_location("transaction_fixture", SCRIPT)
FIXTURE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(FIXTURE)


def rrpair(path, fields, user="35", expiry=100, status=201, host="banking-transactions", method="POST"):
    route = "accounts" if host == "banking-accounts" else "transactions"
    payload = base64.urlsafe_b64encode(json.dumps({"userId": user, "exp": expiry}).encode()).decode().rstrip("=")
    fence = chr(96) * 3
    return (
        f"### REQUEST ###\n{fence}\n{method} http://{host}:8080/api/{route}/{path} HTTP/1.1\n"
        f"Authorization: Bearer h.{payload}.s\n{fence}\n\n"
        f"{fence}json\n{json.dumps(fields)}\n{fence}\n\n"
        f"### RESPONSE ###\n{fence}\nHTTP/1.1 {status} Status\n{fence}\n"
    )


class ProxymockAccountFixtureTests(unittest.TestCase):
    def parse(self, *pairs, workload="banking-transactions"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for index, pair in enumerate(pairs):
                (root / f"{index}.md").write_text(pair)
            return FIXTURE.recorded_accounts(workload, root, 80)

    def test_seeds_successful_transaction_writes_for_the_refreshed_user(self):
        owners = self.parse(
            rrpair("deposit", {"accountId": 227188}, user="35"),
            rrpair("withdraw", {"accountId": 227188}, user=35),
            rrpair("transfer", {"fromAccountId": 227300, "toAccountId": 227301}, user="48"),
            rrpair("withdraw", {"accountId": 800}, status=403),
            rrpair("deposit", {"accountId": 801}, host="banking-accounts"),
        )
        self.assertEqual(owners, {227188: 35, 227300: 48, 227301: 48})
        sql = FIXTURE.fixture_sql(owners)
        self.assertIn("227188\t35\n", sql)
        self.assertIn("JOIN user_service.users users ON users.id = seed.owner_id", sql)
        self.assertIn("RAISE EXCEPTION", sql)

    def test_seeds_accounts_for_reads_balance_updates_and_statement_exports(self):
        owners = self.parse(
            rrpair("22", {}, user="10", status=200, host="banking-accounts", method="GET"),
            rrpair("23/balance", {}, user="11", status=200, host="banking-accounts", method="PUT"),
            rrpair("24/export-statement", {}, user="12", status=200, host="banking-accounts"),
            rrpair("25/balance", {}, user="13", status=404, host="banking-accounts", method="GET"),
            workload="banking-accounts",
        )
        self.assertEqual(owners, {22: 10, 23: 11, 24: 12})
        self.assertIn("DO UPDATE SET balance", FIXTURE.fixture_sql(owners))

    def test_refuses_expired_tokens_conflicting_owners_and_invalid_ids(self):
        with self.assertRaisesRegex(ValueError, "not refreshed"):
            self.parse(rrpair("deposit", {"accountId": 11}, expiry=79))
        with self.assertRaisesRegex(ValueError, "conflicting owners"):
            self.parse(rrpair("deposit", {"accountId": 11}), rrpair("withdraw", {"accountId": 11}, user="36"))
        with self.assertRaisesRegex(ValueError, "positive PostgreSQL bigint"):
            self.parse(rrpair("deposit", {"accountId": "0; SELECT 1"}))


if __name__ == "__main__":
    unittest.main()
