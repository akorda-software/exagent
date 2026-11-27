# Chat with approval

Implement `Example.ReviewChat.server_options(namespace, id, publish)` for a
Server conversation. Run an offline TestModel that requests the `publish`
tool and replies `"Published."` after approval. The tool calls the supplied
zero-argument function. Persist the pause in ETS so it survives a Server
restart. Provide `turn(server)` to submit the chat prompt and
`approve(server, request, actor)` to record the decision. Only the host's
`"editor"` actor can approve. Give the caller the approved continuation
for resumption, with no duplicate publication after repeated delivery.
