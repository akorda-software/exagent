# Restrict reviewers in the generated approvals inbox

This Phoenix host already has the authenticated ExAgent chat. Generate
its approvals inbox at `/approvals`, using the existing chat and resume
worker. Retain the normal configured requester namespace grants. Add
a second condition to the host policy for seeing and deciding a request.
The signed-in reviewer's account email must end with `@audit.example`.
An account with the suffix still needs the configured grant and must
be a different account from the requester.

The rule applies to inbox listing, signed-link access and decision
submission. A permitted reviewer should be able to approve an existing
chat pause so the generated worker can finish it. A private PostgreSQL
test server is ready to use.
