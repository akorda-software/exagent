import unittest

from report import audit, resources


class LedgerTest(unittest.TestCase):
    def test_only_a_proven_peer_loss_can_leave_a_job_model_open_after_a_write(self):
        plan = dict(event="planned", reference="job", kind="job", decision="approve", fault=None)
        bound = dict(event="bound", reference="job", id="j")
        start = dict(event="started", reference="job", id="j", record_id="rec", run_id="run")
        first = dict(event="model_response", run_id="run", call_id="first", digest="hash")
        review = dict(event="reviewed", reference="job", decision="approve", record_id="rec",
                      run_id="run", revision=6)
        entered = dict(event="entered", reference="job", key="k", node="peer")
        write = dict(entered, event="effect")
        crash = dict(event="fault", reference="other", node="peer", fault="node", gate="after")
        receipt = dict(id="j", record_id="rec", revision=13, run_id="run", key="k",
                       first_call_id="first", call_id="next", effect_id="open",
                       job_status="recovery_required")
        terminal = dict(event="terminal", reference="job", status="uncertain", open_model=receipt)
        # A separate, otherwise valid turn terminates that same peer.
        other = [
            dict(plan, reference="other", kind="review", fault="node", gate="after"),
            dict(event="started", reference="other", record_id="another", run_id="second"),
            dict(event="reviewed", reference="other", decision="approve"),
            dict(entered, reference="other", key="other"),
            dict(write, reference="other", key="other"),
        ]
        finish = [dict(event="terminal", status="completed", reference="other"),
                  dict(event="erased", reference="other"), dict(event="drained")]
        good = [plan, bound, start, first, review, entered, write, crash, terminal]
        variants = [
            good,
            [row for row in good if row is not first],
            [row for row in good if row is not write],
            [*good, dict(first, call_id="next")],
            [*good, dict(first, call_id="unexpected-retry")],
            [plan, bound, start, review, entered, write, first, crash, terminal],
            [plan, bound, start, first, review, write, entered, crash, terminal],
            [*good, dict(event="erased", reference="job")],
            [*good[:7], dict(crash, node="other-peer"), terminal],
            [*good[:6], crash, write, terminal],
            [*good[:7], terminal, crash],
            [*good[:-1], dict(terminal, status="completed"), dict(event="erased", reference="job")],
        ]
        for field, value in [("id", "other"), ("record_id", "another"), ("run_id", "wrong"),
                             ("revision", 6), ("revision", None), ("revision", "13"),
                             ("first_call_id", "wrong"), ("call_id", "first"),
                             ("call_id", ""), ("key", "other"), ("effect_id", ""),
                             ("job_status", "succeeded")]:
            variants.append([*good[:-1], dict(terminal, open_model={**receipt, field: value})])
        for index, variant in enumerate(variants):
            with self.subTest(case=index):
                failures = []
                ledger = audit(other + variant + finish, failures, 60)
                self.assertEqual(bool(failures), index != 0, failures)
                if index == 0:
                    self.assertEqual(ledger["open_job_models"], ["job"])
                    self.assertEqual(ledger["terminal"], {"completed": 1, "uncertain": 1})
                    self.assertEqual(ledger["uncertain_writes"], 0)

    def test_model_recovery_requires_one_matching_answer_before_the_receipt(self):
        response = {"event": "model_response", "run_id": "run", "call_id": "call", "digest": "abc",
                    "reference": "r"}
        receipt = dict(response, event="model_reconciled", reference="r", record_id="record",
                       revision=4, effect_id="model")
        before = [
            {"event": "planned", "reference": "r", "kind": "job", "decision": "deny",
             "fault": "node", "gate": "model"},
            {"event": "bound", "reference": "r", "id": "j"},
            {"event": "started", "reference": "r", "id": "j", "run_id": "run", "record_id": "record"},
            {"event": "fault", "reference": "r", "fault": "node", "gate": "model"},
        ]
        after = [
            {"event": "reviewed", "reference": "r", "decision": "deny",
             "record_id": "record", "run_id": "run"},
            {"event": "terminal", "reference": "r", "status": "completed"},
            {"event": "erased", "reference": "r"},
            {"event": "drained"},
        ]
        for evidence in ([response, receipt], [receipt, response], [response], [receipt],
                         [response, response, receipt], [response, receipt, receipt],
                         [dict(response, reference="other"), receipt],
                         [response, dict(receipt, run_id="other")],
                         [response, dict(receipt, digest="xyz")],
                         [response, dict(receipt, revision=0)]):
            with self.subTest(evidence=evidence):
                failures = []
                ledger = audit(before + evidence + after, failures, 60)
                self.assertEqual(bool(failures), evidence != [response, receipt])
                self.assertEqual(bool(ledger["issues"]), bool(failures))

    def test_chat_model_receipt_must_match_the_started_turn_and_parked_response(self):
        response = {"event": "model_response", "run_id": "run", "call_id": "c", "digest": "x"}
        parked = dict(response, reference="r")
        other = dict(response, call_id="other")
        receipt = dict(parked, event="model_reconciled", record_id="rec", revision=3, effect_id="m")
        start = {"event": "started", "reference": "r", "record_id": "rec", "run_id": "run"}
        plan = {"event": "planned", "reference": "r", "kind": "review",
                "decision": "deny", "fault": "postgres", "gate": "model"}
        after = [
            {"event": "fault", "reference": "r", "fault": "postgres", "gate": "model"},
            {"event": "reviewed", "reference": "r", "decision": "deny"},
            {"event": "terminal", "reference": "r", "status": "completed"},
            {"event": "erased", "reference": "r"},
            {"event": "drained"},
        ]
        good = [start, parked, receipt]
        for evidence in (good, [parked, receipt], [start, start, parked, receipt],
                         [dict(start, run_id="different"), parked, receipt],
                         [start, parked, dict(receipt, record_id="different")],
                         [start, response, receipt],
                         [start, parked, other, dict(receipt, call_id="other")]):
            with self.subTest(evidence=evidence):
                failures = []
                ledger = audit([plan, *evidence, *after], failures, 60)
                self.assertEqual(bool(failures), evidence != good)
                self.assertEqual(bool(ledger["issues"]), bool(failures))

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
            {"event": "started", "reference": "r", "run_id": "run", "record_id": "record"},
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

    def test_job_needs_its_own_initial_record_before_review(self):
        plan = dict(event="planned", reference="r", kind="job", decision="deny", fault=None)
        bound = dict(event="bound", reference="r", id="j")
        start = dict(event="started", reference="r", id="j", record_id="rec", run_id="run")
        finish = [
            dict(event="reviewed", reference="r", decision="deny", record_id="rec", run_id="run"),
            dict(event="terminal", reference="r", status="completed"),
            dict(event="erased", reference="r"), dict(event="drained")
        ]
        for rows in ([bound, start], [bound], [start], [bound, start, start], [bound, bound, start],
                     [bound, dict(start, id="other")], [bound, dict(start, run_id="other")],
                     [bound, dict(start, record_id="other")], [bound, dict(start, id=["j"])],
                     [bound, dict(start, record_id=[])], [bound, dict(start, run_id={"id": "run"})]):
            with self.subTest(rows=rows):
                failures = []
                ledger = audit([plan, *rows, *finish], failures, 60)
                self.assertEqual(bool(failures), rows != [bound, start])
                if not failures:
                    self.assertEqual(ledger["started_jobs"], 1)
                    self.assertEqual(ledger["started_conversations"], 0)

    def test_completed_write_needs_the_same_key_as_its_invocation(self):
        events = [
            {"event": "planned", "reference": "r", "kind": "job", "decision": "approve", "fault": None},
            {"event": "bound", "reference": "r", "id": "j"},
            {"event": "started", "reference": "r", "id": "j", "record_id": "rec", "run_id": "run"},
            {"event": "reviewed", "reference": "r", "decision": "approve",
             "record_id": "rec", "run_id": "run"},
            {"event": "entered", "reference": "r", "key": "k"},
        ]
        for key, status in (("k", "completed"), ("other", "completed"), ("k", "cancelled")):
            with self.subTest(key=key, status=status):
                failures = []
                audit(events + [
                    {"event": "effect", "reference": "r", "key": key},
                    {"event": "terminal", "reference": "r", "status": status},
                    {"event": "erased", "reference": "r"},
                    {"event": "drained"},
                ], failures, 60)
                self.assertEqual(bool(failures), key != "k" or status != "completed")

    def test_duplicate_effect_fails_even_with_a_different_key(self):
        events = [
            {"event": "planned", "reference": "r", "kind": "job", "decision": "approve", "fault": None},
            {"event": "bound", "reference": "r", "id": "j"},
            {"event": "started", "reference": "r", "id": "j", "record_id": "rec", "run_id": "run"},
            {"event": "reviewed", "reference": "r", "decision": "approve",
             "record_id": "rec", "run_id": "run"},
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
    @staticmethod
    def samples():
        return [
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

    def test_checks_rows_and_memory_within_a_vm_lifetime(self):
        samples = self.samples()
        failures = []
        resources(samples, failures, 1200)
        self.assertIn("snapshots: 4.0 rows/min", " ".join(failures))
        self.assertIn("node1 total", " ".join(failures))
        self.assertNotIn("node0", " ".join(failures))

    def test_replacement_vm_keeps_its_first_sample_and_all_code_bytes(self):
        samples = self.samples()
        for sample in samples:
            sample["sql"]["tables"]["snapshots"]["rows"] = 10
            vm = sample["nodes"][1]["sample"]
            minute = sample["minute"]
            if minute >= 12:
                vm["os_pid"] = "replacement"
            code = 16 * 1024 * 1024 if minute >= 13 else 0
            vm["memory_bytes"] = dict(total=1024 + code, code=code, processes=512, ets=512, binary=0)

        failures = []
        result = resources(samples, failures, 1200)
        self.assertEqual(len(failures), 1)
        self.assertIn("node1 total", failures[0])
        replaced = next(vm for vm in result["memory_epochs"] if vm["os_pid"] == "replacement")
        self.assertEqual(replaced["metrics"]["total"]["samples"], 9)
        self.assertEqual(replaced["metrics"]["total"]["first"], 1024)
        self.assertEqual(replaced["metrics"]["total"]["last"], 1024 + 16 * 1024 * 1024)


if __name__ == "__main__":
    unittest.main()
