# Offline Eval case

Implement `Example.OrderEval.evaluate(model)`. Evaluate the supplied
model on a case called `pending-order` asking for the status of order 9.
Use a deterministic exact-text criterion. The intended answer is
`"pending"`. Return the ExAgent report so a host test can distinguish a
pass, a graded mismatch, and a target or grader error.
