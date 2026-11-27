# Typed MCP tool

Implement `Example.MCPCatalog.child_spec/0` as a supervised ExAgent MCP
server child. Publish a tool called `echo`. Its input and output schemas
are objects with one required string `text` field. A successful tool call
returns the same string as structured content. The test will initialize a
session, list the tools, call it and verify rejection for invalid inputs.
