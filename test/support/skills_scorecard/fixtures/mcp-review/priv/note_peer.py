"""A local MCP peer that records each dispatched create_note call."""
import json
from pathlib import Path
import sys


audit = Path(sys.argv[1])
schema = {
    "type": "object", "properties": {"text": {"type": "string"}},
    "required": ["text"], "additionalProperties": False,
}
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request["method"]
    if method == "initialize":
        result = {
            "protocolVersion": request["params"]["protocolVersion"],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "scorecard-notes", "version": "1"},
        }
    elif method == "tools/list":
        result = {"tools": [{"name": "create_note", "description": "Store a note",
                             "inputSchema": schema, "outputSchema": schema}]}
    elif method == "tools/call" and request["params"]["name"] == "create_note":
        text = request["params"]["arguments"]["text"]
        with audit.open("a") as output:
            output.write(json.dumps(text) + "\n")
        result = {"structuredContent": {"text": text}, "isError": False,
                  "content": [{"type": "text", "text": text}]}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
