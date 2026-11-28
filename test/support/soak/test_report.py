import unittest

from report import audit, resources


class LedgerTest(unittest.TestCase):
    def test_a_missing_review_fails_the_workload_without_counting_a_lost_approved_effect(self):
        events = [
            {"event": "planned", "reference": "r", "kind": "child", "decision": "approve",
             "fault": None},
            {"event": "bound", "reference": "r", "id": "conversation"},
            {"event": "issue", "reference": "r", "error": "C7 pending: :ready"},
            {"event": "drained"},
        ]
        failures = []
        ledger = audit(events, failures, 60)
        self.assertEqual(ledger["unmarked_missing"], [])
        self.assertIn("r: no confirmed review", ledger["issues"])
        self.assertIn("r: C7 pending: :ready", ledger["issues"])
        self.assertTrue(failures)

    def test_missing_effect_requires_an_exact_uncertain_write(self):
        plan = {"event": "planned", "reference": "r", "kind": "review", "decision": "approve",
                "fault": "owner", "gate": "before"}
        after_review = [
            plan,
            {"event": "reviewed", "reference": "r", "decision": "approve"},
            {"event": "entered", "reference": "r", "key": "k"},
            {"event": "fault", "reference": "r", "fault": "owner", "gate": "before"},
            {"event": "terminal", "reference": "r", "status": "uncertain"},
            {"event": "drained"},
        ]
        marker = {"event": "uncertain", "reference": "r", "run_status": "uncertain",
                  "record_id": "record", "revision": 2, "effect_id": "write", "key": "k"}
        for evidence, lost in (([], ["r"]), ([dict(marker, key="other")], ["r"]), ([marker], [])):
            with self.subTest(evidence=evidence):
                failures = []
                summary = audit(after_review + evidence, failures, 60)
                self.assertEqual(summary["unmarked_missing"], lost)
                self.assertEqual(bool(failures), bool(lost))

    def test_duplicate_effect_fails_even_with_a_different_key(self):
        events = [
            {"event": "planned", "reference": "r", "kind": "job", "decision": "approve", "fault": None},
            {"event": "reviewed", "reference": "r", "decision": "approve"},
            {"event": "effect", "reference": "r", "key": "original"},
            {"event": "effect", "reference": "r", "key": "replacement"},
            {"event": "terminal", "reference": "r", "status": "completed"},
            {"event": "erased", "reference": "r"},
            {"event": "drained"},
        ]
        failures = []
        self.assertEqual(audit(events, failures, 60)["duplicates"], ["r"])
        self.assertIn("duplicate deliveries", " ".join(failures))


class ResourceTest(unittest.TestCase):
    def test_checks_rows_and_memory_within_a_vm_lifetime(self):
        samples = [
            {
                "minute": minute,
                "elapsed_ms": minute * 60_000,
                "nodes": [
                    {"slot": slot, "node": f"node{slot}", "sample": {
                        "os_pid": str(slot), "schedulers": 4, "process_count": 50, "ets_tables": 20,
                        "memory_bytes": {kind: 1000 + (2_000_000 * minute if slot == 1 else 0)
                                         for kind in ("total", "processes", "binary", "ets")},
                    }}
                    for slot in range(3)
                ],
                "sql": {"markers": minute * 4, "expired_markers": minute * 4, "pruned_jobs": 0,
                        "tables": {"snapshots": {"rows": 10 + minute * 4, "bytes": 4096}}},
            }
            for minute in range(21)
        ]
        failures = []
        resources(samples, failures, 1200)
        self.assertIn("snapshots: 4.0 rows/min", " ".join(failures))
        self.assertIn("node1 total", " ".join(failures))
        self.assertNotIn("node0", " ".join(failures))


if __name__ == "__main__":
    unittest.main()
