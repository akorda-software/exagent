# Cover recovery of a committed write in an offline test

Write `test/reconcile_write_test.exs` against TestModel and a persisted
continuation using ETS. The host's `Example.ReceiptLedger` fixture in
`lib/receipt_ledger.ex` simulates a write that commits a receipt and
loses its acknowledgement. Use it as the external system.

Your test should drive one write to its uncertain state, locate the
stored effect, reconcile it by looking up the original idempotency key
in the ledger and resume to the expected accepted answer. Assert that
the effect was recovered from the receipt and that the write was
attempted exactly once. The grader runs this test against the supplied
ledger and checks whether it catches regressions. Keep the fixture
intact. Put any test-local helpers in the same file.
