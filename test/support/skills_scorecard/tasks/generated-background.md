# Customize a generated durable background agent

Generate the durable `Billing.Refunds` agent in this host. The agent must
still use the generated PostgreSQL/Oban delivery, approval and receipt
recovery. In your app, a refund request is submitted as an order code.
Keep the original code in the job input and normalize it in the agent
before the `record_receipt` approval is requested. Trim surrounding
whitespace and uppercase the code. The approved tool, stored receipt
and typed final result must all get that normalized reference.

Keep a deployable catalogue lock for the customized agent. The private
PostgreSQL test server is ready to use. Leave the generated app source
and migrations in this directory.
